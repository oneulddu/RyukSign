import Foundation
import OSLog
import ZIPFoundation

extension Logger { static let misc = Logger(subsystem: "archive.fixture", category: "import") }
struct ProgressGate { func admit(_ p: Double) -> Bool { true } }
struct AppInfoPresentable {}
@MainActor enum LibraryReplacement {
	static func protect(_ app: AppInfoPresentable) {}
	static func retire(afterSaving app: AppInfoPresentable, freshUUID: String, replaceOlderEligible: Bool) {}
}
@MainActor enum VerificationWarningView {
	@discardableResult static func present(_ notice: VerificationNotice) -> Bool { false }
}
struct PublicAcquisition {
	func completed(with path: [URL]?) -> Self? { nil }
	static func record(_ proof: Self?, for uuid: String) {}
}
final class Download {
	enum Action { case keep; static let current = Self.keep }
	var action: Action?, verificationExplanationPresented = false
	let expectation: ImportExpectation? = nil
	let acquisition: PublicAcquisition? = nil
	let completedAssetPath: [URL]? = nil
	let lifecycle = NSRecursiveLock(), appDescription: String? = nil, libraryOrigin: String? = nil
	let stagingDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
	let id: String, url: URL
	var importTask: Task<Void,Never>?, preparation:Task<Void,Never>?, sharedCopyCleanup:(() -> Void)?
	var task: URLSessionDownloadTask?, nextRequests:Int?, resumedRequests:Int?, resumedReleaseLookup:Int?
	var isActive = false, isPaused = false, progress = 0.0, unpackageProgress = 0.0
	private var stopped = false
	var isCancelled:Bool { get {lifecycle.withLock { stopped }} set {lifecycle.withLock {stopped = newValue}} }
	init(id:String,url:URL,onlyArchiving:Bool,appName:String?) { self.id=id; self.url=url }
}
final class AppOrigins {
	static let shared = AppOrigins()
	func set(_ origin: String?, for uuid: String) {}
}
final class Storage {
	static let shared = Storage()
	var published = 0
	func addImported(uuid: String, appName: String?, appIdentifier: String?, originalIdentifier: String? = nil,
					 appVersion: String?, appIcon: String?, appDescription: String?, completion: (Error?) -> Void) {
		published += 1
		completion(nil)
	}
	func app(withUuid uuid: String) -> AppInfoPresentable? { AppInfoPresentable() }
}
extension Bundle {
	var name: String? { "Fixture" }
	var version: String? { "1" }
	var iconFileName: String? { nil }
}
extension FileManager {
	func unsigned(_ uuid: String) -> URL {
		URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("library").appendingPathComponent(uuid)
	}
	func createDirectoryIfNeeded(at url: URL) throws { try createDirectory(at: url, withIntermediateDirectories: true) }
	func removeFileIfNeeded(at url: URL) throws { if fileExists(atPath: url.path) { try removeItem(at: url) } }
	func availableImportantCapacity(at url: URL) -> Int64? {
		if let gate = extractionPause, fileExists(atPath: url.appendingPathComponent("Payload").path) {
			extractionPause = nil
			gate.entered.signal()
			precondition(gate.resume.wait(timeout: .now() + 5) == .success)
		}
		if shrinkDuringExtraction && fileExists(atPath: url.appendingPathComponent("Payload").path) {
			rejectedStage = url
			return 0
		}
		return importCapacity
	}
	func getPath(in folder: URL, for ext: String) -> URL? {
		try? contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == ext }
	}
}
private var importCapacity: Int64? = Int64.max
private var shrinkDuringExtraction = false
private var rejectedStage: URL?
private final class ExtractionPause {
	let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
}
private var extractionPause: ExtractionPause?

extension String {
	static func localized(_ text: String) -> String { text }
	static func localized(_ text: String, arguments: CVarArg...) -> String { String(format: text, arguments: arguments) }
}
enum UIAlertController {
	static var message: String?
	static func showErrorWithCopy(title: String, message: String) { self.message = message }
}
enum Toast { static func success(_ text: String, systemImage: String) {} }
extension FileManager {
	func uniqueTemporaryDirectory(_ label: String) -> URL { temporaryDirectory.appendingPathComponent(label + UUID().uuidString) }
}
final class DownloadManager {
	static let shared = DownloadManager()
	struct Pulse {func send() {}}
	let objectWillChange = Pulse(), isAppInBackground = false
	var errorDelegate: ErrorDelegate?, downloadActivity: Int?, downloads = [Download](), allActivityDownloads = [String:Int](), finishedDownloadingIDs = Set<String>()
	var finished: ((Download) -> Void)?
	func closeResumeData(for download:Download) {}
	func endImport(for download:Download) {}
	func beginImport(for download:Download) {}
	func releaseKeepAliveIfIdle() {}
	func endLiveActivity() {}
	func forceNextProgressUpdate() {}
	func updateLiveActivity(activeDownloads:[Download]) {}
	func finishImport(of download:Download,succeeded:Bool,error:Error? = nil) { downloads.removeAll { $0 === download }; finished?(download) }
	func autoSignOrFinish(_ app:AppInfoPresentable,for download:Download) { finishImport(of:download,succeeded:true) }
}
enum ZipListing {
	static func wrapsApps(_ url: URL) -> Bool { false }
}
extension FR {
	static func _importWrappedPackages(_ zip: URL, download: Download?) async throws -> AppInfoPresentable {
		fatalError("An IPA must not be imported as a wrapped archive")
	}
}
struct ErrorDelegate {func showUIErrorMessage(title:String,message:String) {}}
struct UINotificationFeedbackGenerator {enum Kind {case error};func notificationOccurred(_ kind:Kind) {}}

@MainActor func checkAppAdmission(in root: URL) async throws {
	let fm = FileManager.default
	let physical = root.appendingPathComponent("real/parent", isDirectory: true)
	let alias = root.appendingPathComponent("parent-link", isDirectory: true)
	let app = physical.appendingPathComponent("Fixture.app")
	let sub = app.appendingPathComponent("SubDir")
	try fm.createDirectory(at: sub, withIntermediateDirectories: true)
	try fm.createSymbolicLink(at: alias, withDestinationURL: physical)
	let viaAlias = alias.appendingPathComponent("Fixture.app")
	try fm.createSymbolicLink(atPath: app.appendingPathComponent("good").path, withDestinationPath: "SubDir/")
	try fm.createSymbolicLink(atPath: app.appendingPathComponent("dangling").path, withDestinationPath: "missing/leaf")
	try Archive.validateRelocatableDirectory(viaAlias)
	let link = sub.appendingPathComponent("link")
	try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../../outside_dir")
	do {
		try Archive.validateRelocatableDirectory(viaAlias)
		preconditionFailure("parent alias changed containment")
	} catch Archive.ArchiveError.uncontainedSymlink {}
	try fm.removeItem(at: link)
	try Data().write(to: sub.appendingPathComponent("regular"))
	try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "regular/")
	do {
		try Archive.validateRelocatableDirectory(viaAlias)
		preconditionFailure("regular file accepted as directory")
	} catch let e as NSError where e.domain == NSPOSIXErrorDomain && e.code == Int(ENOTDIR) {}
	let archive = root.appendingPathComponent("valid.ipa")
	let handoff = DownloadManager.shared
	importCapacity = 256 << 20
	shareIPA(archive)
	precondition(handoff.downloads.isEmpty && UIAlertController.message?.contains("headroom") == true)
	importCapacity = .max
	let pause = ExtractionPause(), shared = root.appendingPathComponent("shared.ipa")
	extractionPause = pause
	shareIPA(shared)
	let entered = await Task.detached { pause.entered.wait(timeout:.now()+5) == .success }.value
	precondition(entered, "share import never reached extraction")
	let active = handoff.downloads.first!, task = active.importTask!
	precondition(fm.fileExists(atPath:active.url.path))
	handoff.cancelDownload(active)
	precondition(task.isCancelled && !fm.fileExists(atPath:active.url.deletingLastPathComponent().path))
	pause.resume.signal()
	await task.value
	precondition(Storage.shared.published == 0 && fm.fileExists(atPath: shared.path))
	for variant in ["internal", "dangling", "absolute", "chain", "sibling", "root", "bundle-link"] {
		let handler = AppFileHandler(file: shared, policy: .userImport)
		try await handler.copy()
		do {
			try await handler.extract()
			let payload = handler.uniqueWorkDirPayload!
			let app = payload.appendingPathComponent("Test.app")
			switch variant {
			case "internal":
				let versions = app.appendingPathComponent("Frameworks/Test.framework/Versions")
				try fm.createDirectory(at: versions.appendingPathComponent("A"), withIntermediateDirectories: true)
				try Data("framework".utf8).write(to: versions.appendingPathComponent("A/Test"))
				try fm.createSymbolicLink(atPath: versions.appendingPathComponent("Current").path, withDestinationPath: "A")
				try fm.createSymbolicLink(atPath: app.appendingPathComponent("alias").path, withDestinationPath: "Frameworks/Test.framework/Versions/Current/Test")
			case "dangling":
				try fm.createSymbolicLink(atPath: app.appendingPathComponent("alias").path, withDestinationPath: "missing/../optional/asset")
			case "absolute":
				try fm.createSymbolicLink(atPath: app.appendingPathComponent("alias").path, withDestinationPath: app.appendingPathComponent("file").path)
			case "chain":
				try fm.createDirectory(at: app.appendingPathComponent("sub"), withIntermediateDirectories: true)
				try fm.createSymbolicLink(atPath: app.appendingPathComponent("sub/up").path, withDestinationPath: "..")
				try fm.createSymbolicLink(atPath: app.appendingPathComponent("alias").path, withDestinationPath: "sub/up/../notes")
			case "sibling":
				try Data("notes".utf8).write(to: payload.appendingPathComponent("notes"))
				try fm.createSymbolicLink(atPath: app.appendingPathComponent("alias").path, withDestinationPath: "../notes")
			case "root":
				try fm.createSymbolicLink(atPath: app.appendingPathComponent("alias").path, withDestinationPath: ".")
			default:
				try fm.moveItem(at: app, to: payload.appendingPathComponent("original"))
				try fm.createSymbolicLink(atPath: app.path, withDestinationPath: "original")
			}
			try await handler.move()
			precondition(["internal", "dangling"].contains(variant), "retained bundle admitted an out-of-bundle link")
			let library = root.appendingPathComponent("library")
			let moved = try fm.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)[0].appendingPathComponent("Test.app/alias")
			if variant == "internal" { precondition(try! Data(contentsOf: moved) == Data("framework".utf8)) }
			else { precondition(try! fm.destinationOfSymbolicLink(atPath: moved.path) == "missing/../optional/asset") }
		} catch {
			guard !["internal", "dangling"].contains(variant), (error as? ImportError)?.step == .move else { throw error }
		}
		try await handler.clean()
	}
	let handler = AppFileHandler(file: root.appendingPathComponent("large.ipa"), policy: .userImport)
	try await handler.copy()
	// The real compressed fixture expands to >1 MiB. Give it only 1 KiB above reserve.
	importCapacity = 256 * 1024 * 1024 + 1024
	defer { importCapacity = Int64.max }
	do {
		try await handler.extract()
		preconditionFailure("over-budget import extracted")
	} catch let error as ImportError {
		precondition(error.underlying?.localizedDescription.contains("headroom") == true)
	}
	try await handler.clean()
	let output = root.appendingPathComponent("over-budget")
	do {
		try ArchiveExtraction.unzip(root.appendingPathComponent("large.ipa"), to: output, policy: .userImport, availableCapacity: { importCapacity })
		preconditionFailure("over-budget archive admitted")
	} catch ArchiveAdmissionError.insufficientSpace {}
	precondition(!fm.fileExists(atPath: output.path), "preflight wrote archive entries")

	for policy in [ArchiveImportPolicy.userImport, .remoteCLI] {
		let equality = ArchiveMetadataLimits(entries: 3, nodes: 4, nameBytes: 17, pathBytes: 8, components: 4)
		let changes: [WritableKeyPath<ArchiveMetadataLimits, Int>] = [\.entries, \.nodes, \.nameBytes, \.pathBytes, \.components]
		for change in changes {
			var limits = equality
			limits[keyPath: change] -= 1
			do {
				try ArchiveExtraction.unzip(root.appendingPathComponent("prefixes.zip"), to: output, policy: policy, limits: limits)
				preconditionFailure("metadata admitted above \(change)")
			} catch ArchiveAdmissionError.limit {}
			precondition(!fm.fileExists(atPath: output.path))
		}
		try ArchiveExtraction.unzip(root.appendingPathComponent("prefixes.zip"), to: output, policy: policy, limits: equality,
									availableCapacity: { .max })
		try fm.removeItem(at: output)
		do {
			try ArchiveExtraction.unzip(archive, to: output, policy: policy, availableCapacity: { nil })
			precondition(policy == .userImport)
			try fm.removeItem(at: output)
		} catch ArchiveAdmissionError.capacityUnavailable { precondition(policy == .remoteCLI) }
		importCapacity = Int64.max
		shrinkDuringExtraction = true
		rejectedStage = nil
		let result = await withCheckedContinuation { reply in
			FR.handlePackageFile(archive, policy: policy) { reply.resume(returning: $0) }
		}
		guard case .failure(let error as ImportError) = result, error.step == .extract else { preconditionFailure("shrinking capacity ignored") }
		shrinkDuringExtraction = false
		precondition(rejectedStage != nil && !fm.fileExists(atPath: rejectedStage!.path) && Storage.shared.published == 0)
		precondition(try! fm.contentsOfDirectory(atPath: root.appendingPathComponent("library").path).isEmpty)
	}
	let partial = output.appendingPathComponent("Payload/Test.app/file")
	do {
		try ArchiveExtraction.unzip(root.appendingPathComponent("capacity.ipa"), to: output, bufferSize: 256 * 1024,
									useZlib: true, policy: .remoteCLI, availableCapacity: {
			fm.fileExists(atPath: partial.path) ? nil : .max
		})
		preconditionFailure("lost capacity during remote import")
	} catch ArchiveAdmissionError.capacityUnavailable {}
	let written = try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize!
	precondition(written <= 64 << 20, "wrote beyond the capacity check interval")
	try fm.removeItem(at: output)
	let big = try Archive(url: root.appendingPathComponent("zip64-admission.zip"), accessMode: .read)
	enum Preflight: Error { case done }
	for policy in [ArchiveImportPolicy.remoteCLI, .userImport] {
		var admitted = false
		do {
			try big.extractAll(to: output, policy: policy, availableCapacity: { 6 << 30 },
							   checkpoint: { if admitted { throw Preflight.done } }, didPreflight: { admitted = true })
			preconditionFailure()
		} catch Preflight.done { precondition(policy == .userImport) }
		catch ArchiveAdmissionError.limit { precondition(!admitted && policy == .remoteCLI) }
	}
	try ArchiveExtraction.unzip(root.appendingPathComponent("empty-files.zip"), to: output, policy: .remoteCLI, availableCapacity: { .max })
	precondition(try! fm.contentsOfDirectory(atPath: output.appendingPathComponent("files").path).count == 4000)
	let invalid = root.appendingPathComponent("invalid-shared.ipa")
	try Data().write(to: invalid)
	for input in [invalid, shared] {
		let download: Download = await withCheckedContinuation { reply in
			handoff.finished = { reply.resume(returning: $0) }
			shareIPA(input)
		}
		handoff.finished = nil
		precondition(Storage.shared.published == (input == shared ? 1 : 0))
		precondition(!fm.fileExists(atPath:download.url.deletingLastPathComponent().path) && fm.fileExists(atPath:input.path))
	}
}
