//
//  ZipListing.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import ZIPFoundation

/// What a zip says it contains, without unpacking it
enum ZipListing {
	struct Unsafe: LocalizedError {
		var errorDescription: String? { .localized("This archive tries to write outside its folder.") }
	}

	static func isEncrypted(_ url: URL) -> Bool {
		var encrypted = false
		do {
			try Archive(url: url, accessMode: .read).forEachEntry(includingEncrypted: true) { entry in
				if entry.isEncrypted { encrypted = true }
			}
			return encrypted
		} catch { return false }
	}

	/// True for a zip around apps, like a GitHub Actions artifact
	static func wrapsApps(_ url: URL) -> Bool {
		var hasPayload = false
		var hasApp = false
		do {
			try Archive(url: url, accessMode: .read).forEachEntry(includingEncrypted: true) { entry in
				let name = entry.path
				if name.hasPrefix("Payload/") { hasPayload = true }
				if entry.type == .file, isApp(URL(fileURLWithPath: name, isDirectory: false)) { hasApp = true }
			}
			return hasApp && !hasPayload
		} catch { return false }
	}

	static func isApp(_ url: URL) -> Bool {
		["ipa", "tipa"].contains(url.pathExtension.lowercased()) && !url.lastPathComponent.hasPrefix("._")
	}

	@discardableResult
	static func requireSafe(_ url: URL) throws -> Archive {
		let archive = try Archive(url: url, accessMode: .read)
		try archive.forEachEntry(includingEncrypted: true) { entry in
			do {
				try entry.validatePasswordExtraction()
				let parts = try Archive.memberComponents(entry.path)
				guard !parts.isEmpty || entry.type == .directory else { throw Unsafe() }
			} catch { throw Unsafe() }
		}
		return archive
	}
}
