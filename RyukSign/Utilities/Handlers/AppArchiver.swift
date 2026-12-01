//
//  AppArchiver.swift
//  RyukSign
//
//  Shared "app bundle -> IPA" zipping, used by the installer and the Web Manager server.
//

import Foundation
import Zip
import Zsign

enum AppArchiver {
	/// Zips a prepared `Payload/` directory into an IPA at `ipaURL`.
	static func zip(
		payload: URL,
		to ipaURL: URL,
		compression: ZipCompression,
		progress: ((Double) -> Void)? = nil
	) throws {
		let fm = FileManager.default
		let zipURL = ipaURL.deletingPathExtension().appendingPathExtension("zip")
		try? fm.removeItem(at: zipURL)
		if compression == .NoCompression, !_containsSymlink(in: payload),
		   Zsign.archive(folder: payload.path, to: zipURL.path, prefix: "Payload/", progress: progress) {
			try? fm.removeItem(at: ipaURL)
			try fm.moveItem(at: zipURL, to: ipaURL)
			return
		}
		try? fm.removeItem(at: zipURL)
		try ArchiveBackend.current.engine.zip(directory: payload, to: zipURL, compression: compression, progress: progress)
		try? fm.removeItem(at: ipaURL)
		try fm.moveItem(at: zipURL, to: ipaURL)
	}

	/// Wraps an `.app` bundle in `Payload/` and zips it into an IPA at `ipaURL`.
	static func archive(
		appDir: URL,
		to ipaURL: URL,
		compression: ZipCompression,
		progress: ((Double) -> Void)? = nil
	) throws {
		let fm = FileManager.default
		if compression == .NoCompression, !_containsSymlink(in: appDir) {
			let zipURL = ipaURL.deletingPathExtension().appendingPathExtension("zip")
			try? fm.removeItem(at: zipURL)
			if Zsign.archive(folder: appDir.path, to: zipURL.path, prefix: "Payload/\(appDir.lastPathComponent)/", progress: progress) {
				try? fm.removeItem(at: ipaURL)
				try fm.moveItem(at: zipURL, to: ipaURL)
				return
			}
			try? fm.removeItem(at: zipURL)
		}

		let work = fm.uniqueTemporaryDirectory("FeatherArchive")
		let payload = work.appendingPathComponent("Payload")
		defer { try? fm.removeItem(at: work) }

		try fm.createDirectoryIfNeeded(at: payload)
		try fm.copyItem(at: appDir, to: payload.appendingPathComponent(appDir.lastPathComponent))
		try zip(payload: payload, to: ipaURL, compression: compression, progress: progress)
	}

	// Zsign.archive only stores regular files, so fall back when a bundle includes symlinks.
	private static func _containsSymlink(in directory: URL) -> Bool {
		guard let enumerator = FileManager.default.enumerator(
			at: directory,
			includingPropertiesForKeys: [.isSymbolicLinkKey],
			options: []
		) else { return false }
		for case let url as URL in enumerator {
			if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
				return true
			}
		}
		return false
	}
}
