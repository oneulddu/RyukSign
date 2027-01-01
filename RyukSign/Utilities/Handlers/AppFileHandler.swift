//
//  IPAHandler.swift
//  RyukSign
//
//  Created by samara on 11.04.2025.
//

import Foundation
import SwiftUI
import OSLog
import ZIPFoundation

final class AppFileHandler: NSObject, @unchecked Sendable {
	static let extractionBufferSize = 256 * 1024

	private let _fileManager = FileManager.default
	private let _uuid = UUID().uuidString
	private let _uniqueWorkDir: URL
	var uniqueWorkDirPayload: URL?

	private var _ipa: URL
	private let policy: ArchiveImportPolicy
	/// Captured before `copy()` relocates `_ipa`, so errors name the file the user shared.
	private let _fileName: String
	private let _install: Bool
	private let _download: Download?
	private let _appDescription: String?
	private var _didAddToDatabase = false

	init(
		file ipa: URL,
		policy: ArchiveImportPolicy,
		install: Bool = false,
		download: Download? = nil
	) {
		self._ipa = ipa
		self.policy = policy
		self._fileName = ipa.lastPathComponent
		self._install = install
		self._download = download
		self._appDescription = download?.appDescription
		self._uniqueWorkDir = _fileManager.temporaryDirectory
			.appendingPathComponent("FeatherImport_\(_uuid)", isDirectory: true)

		super.init()
		Logger.misc.debug("Import initiated for: \(self._ipa.lastPathComponent) with ID: \(self._uuid)")
	}

	/// Builds a detailed, copyable error tagged with the failing step.
	private func _error(_ step: ImportError.Step, reason: String, underlying: Error? = nil) -> ImportError {
		ImportError(step, fileName: _fileName, id: _uuid, reason: reason, underlying: underlying)
	}

	func copy() async throws {
		do {
			try _fileManager.createDirectoryIfNeeded(at: _uniqueWorkDir)

			let destinationURL = _uniqueWorkDir.appendingPathComponent(_ipa.lastPathComponent)

			try _fileManager.removeFileIfNeeded(at: destinationURL)

			guard _fileManager.fileExists(atPath: _ipa.path) else {
				Logger.misc.error("[\(self._uuid)] Source file does not exist: \(self._ipa.path)")
				throw _error(.copy, reason: "The source file no longer exists. It may have been moved or removed before the import finished.")
			}

			// Preflight storage: fail clearly instead of mid-write on a huge IPA.
			let size = try _ipa.resourceValues(forKeys: [.fileSizeKey]).fileSize
			guard let size, size >= 0 else { throw CocoaError(.fileReadUnknown) }
			try policy.checkCompressed(UInt64(size))
			let unit = ArchiveImportPolicy.allocationUnit(at: _uniqueWorkDir)
			let required = try ArchiveImportPolicy.allocatedBytes(UInt64(size), nodes: 1, unit: unit)
			var budget = try ArchiveImportPolicy.SpaceBudget(policy: policy, unit: unit, requiredBytes: required) {
				self._fileManager.availableImportantCapacity(at: self._uniqueWorkDir)
			}
			if policy == .remoteCLI {
				try budget.chargeNode()
				try Data().write(to: destinationURL, options: .withoutOverwriting)
				let source = try FileHandle(forReadingFrom: _ipa)
				defer { try? source.close() }
				let output = try FileHandle(forWritingTo: destinationURL)
				var remaining = size
				while let chunk = try source.read(upToCount: Self.extractionBufferSize), !chunk.isEmpty {
					guard chunk.count <= remaining else { throw CocoaError(.fileReadCorruptFile) }
					try budget.chargeData(UInt64(chunk.count), at: UInt64(size - remaining))
					try output.write(contentsOf: chunk)
					remaining -= chunk.count
				}
				try output.close()
				guard remaining == 0 else { throw CocoaError(.fileReadCorruptFile) }
				try budget.verifyReserve()
			} else {
				try _fileManager.copyItem(at: _ipa, to: destinationURL)
			}
			_ipa = destinationURL
			Logger.misc.info("[\(self._uuid)] File copied to: \(self._ipa.path)")
		} catch let error as ImportError {
			throw error
		} catch {
			Logger.misc.error("[\(self._uuid)] Copy failed: \(error.localizedDescription)")
			throw _error(.copy, reason: error.localizedDescription, underlying: error)
		}
	}

	func extract() async throws {
		let download = self._download
		try ImportVerification.verifyBytes(_ipa, expected: download?.expectation?.sha256)

		do {
			// The synchronous extractor cannot be cancelled by a task-group timer. Await its
			// actual result before allowing the caller to move or clean the extracted files.
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
				DispatchQueue.global(qos: .userInitiated).async {
					let gate = ProgressGate()
					do {
						// KorSign's extractor: 256KB buffers and system zlib cut CPU time by about
						// a third versus Zip's 4KB loop, and it checks paths and CRCs per entry.
						try ArchiveExtraction.unzip(
							self._ipa,
							to: self._uniqueWorkDir,
							bufferSize: Self.extractionBufferSize,
							useZlib: true,
							policy: self.policy,
							availableCapacity: { FileManager.default.availableImportantCapacity(at: self._uniqueWorkDir) },
							checkpoint: { if download?.isCancelled == true { throw CancellationError() } },
							progress: { progress in
								guard let download = download, gate.admit(progress) else { return }
								DispatchQueue.main.async {
									download.unpackageProgress = progress
								}
							}
						)

						self.uniqueWorkDirPayload = self._uniqueWorkDir.appendingPathComponent("Payload")
						continuation.resume()
					} catch {
						continuation.resume(throwing: error)
					}
				}
			}
		} catch is CancellationError {
			throw CancellationError()
		} catch let error as ImportError {
			throw error
		} catch {
			Logger.misc.error("[\(self._uuid)] Extract failed: \(error.localizedDescription)")
			throw _error(.extract, reason: "The IPA could not be extracted. It may be corrupted, incomplete, or password-protected.\nUnderlying: \(error.localizedDescription)", underlying: error)
		}
	}

	func move() async throws {
		guard let payloadURL = uniqueWorkDirPayload else {
			Logger.misc.error("[\(self._uuid)] Payload URL is nil")
			throw _error(.payload, reason: "The Payload folder was missing after extraction. The IPA may be malformed.")
		}

		do {
			let app = try ArchiveExtraction.retainedApp(in: payloadURL)
			let os = ProcessInfo.processInfo.operatingSystemVersion
			if let notice = try ImportVerification.inspect(app, expecting: _download?.expectation,
					deviceOS: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)") {
				await VerificationWarningView.present(notice)
			}
			let destinationURL = try await _directory()
			try _fileManager.createDirectory(at: destinationURL, withIntermediateDirectories: true)
			try _fileManager.moveItem(at: app, to: destinationURL.appendingPathComponent(app.lastPathComponent))

			try? _fileManager.removeItem(at: _uniqueWorkDir)
		} catch let notice as VerificationNotice {
			throw notice
		} catch let error as ArchiveExtraction.MainAppCountError {
			throw VerificationNotice(rejected: true, field: "Main .app bundles in Payload", expected: "1", actual: "\(error.count)")
		} catch let error as ImportError {
			throw error
		} catch {
			Logger.misc.error("[\(self._uuid)] Move failed: \(error.localizedDescription)")
			throw _error(.move, reason: error.localizedDescription, underlying: error)
		}
	}

	@MainActor @discardableResult
	func addToDatabase() async throws -> AppInfoPresentable {
		let app = try await _directory()

		guard let appUrl = _fileManager.getPath(in: app, for: "app") else {
			Logger.misc.error("[\(self._uuid)] Could not find .app in Payload")
			throw _error(.database, reason: "Could not find the .app bundle inside the Payload folder.")
		}

		guard let bundle = Bundle(url: appUrl) else {
			Logger.misc.error("[\(self._uuid)] Could not create bundle from: \(appUrl.path)")
			throw _error(.database, reason: "The app bundle could not be read. It may be corrupted or incomplete.")
		}

		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			_download?.lifecycle.lock()
			defer { _download?.lifecycle.unlock() }
			guard !Task.isCancelled, _download?.isCancelled != true else {
				continuation.resume(throwing: CancellationError())
				return
			}
			// Await the save result before cleanup can remove its payload. A timeout cannot
			// cancel Core Data and could otherwise leave a late saved row with missing files.
			Storage.shared.addImported(
				uuid: _uuid,
				appName: bundle.name,
				appIdentifier: bundle.bundleIdentifier,
				appVersion: bundle.version,
				appIcon: bundle.iconFileName,
				appDescription: _appDescription
			) { error in
				if let error = error {
					Logger.misc.error("[\(self._uuid)] Database add failed: \(error.localizedDescription)")
					continuation.resume(throwing: self._error(.database, reason: error.localizedDescription, underlying: error))
				} else {
					Logger.misc.info("[\(self._uuid)] Added to database")
					continuation.resume()
				}
			}
		}

		_didAddToDatabase = true
		let proof = await MainActor.run { self._download?.acquisition?.completed(with:self._download?.completedAssetPath) }
		PublicAcquisition.record(proof, for: _uuid)
		AppOrigins.shared.set(_download?.libraryOrigin, for: _uuid)

		// The library row has to be read on the context's own queue.
		guard let imported = Storage.shared.app(withUuid: _uuid) else {
			throw _error(.database, reason: "The app was saved but could not be read back from the library.")
		}

		return imported
	}

	private func _directory() async throws -> URL {
		// Documents/Feather/Unsigned/\(UUID)
		_fileManager.unsigned(_uuid)
	}

	@MainActor func register(replaceOlderEligible: Bool) async throws -> AppInfoPresentable {
		if let download = _download, download.action == nil { download.action = .current }
		let durable = _download.map { $0.action == .keep } ?? replaceOlderEligible
		if !durable { LibraryScratch.protect(_uuid, owner: self) }
		let app = try await addToDatabase()
		if !durable { LibraryScratch.protect(_uuid, owner: app as AnyObject) }
		LibraryReplacement.retire(afterSaving: app, freshUUID: _uuid, replaceOlderEligible: durable && _download?.isCancelled != true && !Task.isCancelled)
		return app
	}

	func clean() async throws {
		try _fileManager.removeFileIfNeeded(at: _uniqueWorkDir)
		// A moved-but-unregistered payload is unreachable from the library, so it would leak forever.
		if !_didAddToDatabase {
			try? _fileManager.removeFileIfNeeded(at: _fileManager.unsigned(_uuid))
		}
	}
}

@MainActor enum LibraryReplacement {
	static let olderKey = "Feather.replaceOlderOnImport"
	static let sameKey = "Feather.replaceSameVersion"
	static let signedKey = "Feather.replaceSignedCopies"
	static func signingIsDurable(_ app: AppInfoPresentable) -> Bool {
		app.uuid.map { !LibraryScratch.contains($0) } ?? false
	}

	static func retire(afterSaving new: AppInfoPresentable, freshUUID: String, replaceOlderEligible: Bool) {
		let defaults = UserDefaults.standard
		let storage = Storage.shared
		guard replaceOlderEligible, defaults.bool(forKey: olderKey), !new.isSigned || defaults.bool(forKey: signedKey),
			  new.uuid == freshUUID, !LibraryScratch.contains(freshUUID),
			  let identifier = new.identifier, !identifier.isEmpty, let version = new.version, let savedAt = new.date,
			  storage.isReady, !storage.context.hasChanges, let root = storage.getUuidDirectory(for: new),
			  let app = try? ArchiveExtraction.retainedApp(in: root),
			  let metadata = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")),
			  metadata["CFBundleIdentifier"] as? String == identifier,
			  metadata["CFBundleShortVersionString"] as? String == version,
			  let executable = metadata["CFBundleExecutable"] as? String, !executable.isEmpty,
			  executable == (executable as NSString).lastPathComponent, executable != ".", executable != "..",
			  let attributes = try? app.appendingPathComponent(executable).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
			  attributes.isRegularFile == true, let fileSize = attributes.fileSize, fileSize > 0,
			  FileManager.default.isReadableFile(atPath: app.appendingPathComponent(executable).path)
		else { return }
		let rows: [AppInfoPresentable]
		do {
			if new.isSigned { rows = try storage.context.fetch(Signed.fetchRequest()) }
			else { rows = try storage.context.fetch(Imported.fetchRequest()) }
		} catch { return }
		let byUUID = Dictionary(grouping: rows, by: { $0.uuid?.lowercased() })
		guard byUUID[freshUUID.lowercased()]?.count == 1 else { return }
		let protected = BatchJobRunner.protectedAppIDs.union(InstallQueue.shared.apps.compactMap(\.base.uuid))
		let eligible = rows.filter { old in
			guard let uuid = old.uuid, UUID(uuidString: uuid) != nil, uuid != freshUUID, byUUID[uuid.lowercased()]?.count == 1,
				  let date = old.date, date < savedAt,
				  !protected.contains(uuid), !LibraryScratch.contains(uuid), old.identifier == identifier,
				  let order = ImportVerification.order(old.version, version),
				  let oldApp = storage.getAppDirectory(for: old),
				  let info = NSDictionary(contentsOf: oldApp.appendingPathComponent("Info.plist")),
				  info["CFBundleIdentifier"] as? String == identifier,
				  info["CFBundleShortVersionString"] as? String == old.version else { return false }
			return order == .orderedAscending || (order == .orderedSame && defaults.bool(forKey: sameKey))
		}
		storage.deleteApps(eligible)
	}
}

/// Copyable error naming which import step failed; `errorDescription` is the support-friendly
/// text shown to the user, with a reference id to correlate with on-device logs.
struct ImportError: LocalizedError {
	enum Step: String {
		case copy      = "Copying file"
		case diskSpace = "Checking storage"
		case extract   = "Extracting IPA"
		case payload   = "Reading Payload"
		case move      = "Saving app files"
		case database  = "Adding to library"
	}

	let step: Step
	let fileName: String
	let id: String
	let reason: String
	/// Underlying system error, surfaced as domain/code for support.
	let underlying: NSError?

	init(_ step: Step, fileName: String, id: String, reason: String, underlying: Error? = nil) {
		self.step = step
		self.fileName = fileName
		self.id = id
		self.reason = reason
		self.underlying = underlying as NSError?
	}

	var errorDescription: String? {
		var lines: [String] = [
			reason,
			"",
			"File: \(fileName)",
			"Step: \(step.rawValue)",
		]
		if let underlying = underlying {
			lines.append("Detail: \(underlying.domain) (\(underlying.code))")
		}
		lines.append("Ref: \(id)")
		return lines.joined(separator: "\n")
	}
}
