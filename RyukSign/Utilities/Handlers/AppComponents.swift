//
//  AppComponents.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import Zsign

struct AppComponent: Equatable {
	let url: URL
	let executable: URL

	var name: String { url.lastPathComponent }

	func contains(_ text: String) -> Bool {
		guard let data = try? Data(contentsOf: executable, options: .mappedIfSafe) else { return false }
		return data.withUnsafeBytes { bytes in
			bytes.baseAddress.map { memmem($0, bytes.count, text, text.utf8.count) != nil } ?? false
		}
	}

	func loads(_ other: AppComponent) -> Bool {
		MachOReader.dylibs(forExecutableAt: executable).contains(where: other.isLoaded)
	}

	func isLoaded(by path: String) -> Bool {
		path.hasPrefix("@") && path.split(separator: "/").contains(Substring(name))
	}
}

struct AppComponents {
	let app: URL

	var libraries: [AppComponent] {
		get throws {
			let frameworks = app.appendingPathComponent("Frameworks")
			try SigningBundleFiles.validate(frameworks, in: app)
			return try _components(in: [frameworks, app], ["dylib", "framework"])
		}
	}

	var extensions: [AppComponent] {
		get throws { try AppExtensionEnumerator.appexBundles(in: app).map(_component) }
	}

	func remove(matching patterns: [String]) throws -> [String] {
		guard !patterns.isEmpty else { return [] }
		let removable = try libraries + (BuiltInTunnel.isBundled(in: app) ? [] : extensions)
		let matched = removable.filter { patterns.matches(fileName: $0.name) }
		try remove(matched)
		return matched.map(\.name)
	}

	func remove(_ components: [AppComponent]) throws {
		guard !components.isEmpty else { return }

		let left = try (libraries + extensions).filter { !components.contains($0) }
		let main = try SigningBundleFiles.executable(in: app)
		for executable in left.map(\.executable) + [main] {
			let stale = Zsign.listDylibs(appExecutable: executable.path).filter { load in components.contains { $0.isLoaded(by: load) } }
			guard stale.isEmpty || Zsign.removeDylibs(appExecutable: executable.path, using: stale) else {
				throw SigningFileHandlerError.disinjectFailed
			}
		}
		for component in components {
			try FileManager.default.removeItem(at: component.url)
		}
	}

	private func _components(in directories: [URL], _ types: Set<String>) throws -> [AppComponent] {
		try directories
			.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
			.filter { types.contains($0.pathExtension.lowercased()) }
			.map(_component)
	}

	private func _component(_ url: URL) throws -> AppComponent {
		try SigningBundleFiles.validate(url, in: app)
		guard url.pathExtension.lowercased() != "dylib" else { return AppComponent(url: url, executable: url) }
		return AppComponent(url: url, executable: try SigningBundleFiles.executable(in: url))
	}
}

extension [String] {
	func matches(fileName: String) -> Bool {
		contains { $0 == fileName || fnmatch($0, fileName, FNM_CASEFOLD) == 0 }
	}
}
