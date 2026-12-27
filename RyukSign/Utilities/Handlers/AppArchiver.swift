//
//  AppArchiver.swift
//  RyukSign
//

import Foundation

enum AppArchiver {
	static func unzip(_ archive: URL, to destination: URL, progress: ((Double) -> Void)? = nil) async throws {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			DispatchQueue.global(qos: .utility).async {
				continuation.resume(with: Result {
					try ArchiveExtraction.unzip(archive, to: destination, bufferSize: AppFileHandler.extractionBufferSize,
												useZlib: true, policy: .userImport, progress: progress)
				})
			}
		}
	}

	static func zip(
		payload: URL,
		to ipaURL: URL,
		compression: ZipCompression,
		progress: ((Double) -> Void)? = nil
	) throws {
		let fm = FileManager.default
		let work = fm.uniqueTemporaryDirectory("FeatherArchive")
		try fm.createDirectory(at: work, withIntermediateDirectories: false)
		defer { try? fm.removeItem(at: work) }
		let zipURL = work.appendingPathComponent("Archive.zip")
		try ArchiveEngine.zip(directory: payload, to: zipURL, compression: compression, progress: progress)
		try fm.moveItem(at: zipURL, to: ipaURL)
	}

	static func archive(
		appDir: URL,
		to ipaURL: URL,
		compression: ZipCompression,
		progress: ((Double) -> Void)? = nil
	) throws {
		let fm = FileManager.default
		let work = fm.uniqueTemporaryDirectory("FeatherArchive")
		let payload = work.appendingPathComponent("Payload")
		defer { try? fm.removeItem(at: work) }

		try fm.createDirectoryIfNeeded(at: payload)
		try fm.copyItem(at: appDir, to: payload.appendingPathComponent(appDir.lastPathComponent))
		try zip(payload: payload, to: ipaURL, compression: compression, progress: progress)
	}

}
