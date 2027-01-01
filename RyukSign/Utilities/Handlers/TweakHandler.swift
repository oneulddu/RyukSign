//
//  DylibHandler.swift
//  feather
//
//  Created by samara on 8/17/24.
//  Copyright (c) 2024 Samara M (khcrysalis)
//

import Foundation
import Zsign
import OSLog

class TweakHandler {
	private let _fileManager = FileManager.default

	private let _app: URL
	private var _options: Options
	private var _ellekit: URL?
	/// Placed this sign, so same-named tweaks get numbered instead of replaced
	private var _placedNames: Set<String> = []
	private var _failedNames: Set<String> = []

	private enum _Replace {
		case keep, sameName
		/// Also clears numbered copies, only safe for files we ship
		case bundled
	}

	private var _tweakReplace: _Replace { _options.replaceExistingTweaks ? .sameName : .keep }

	init(
		app: URL,
		options: Options = OptionsManager.shared.options
	) {
		self._app = app
		self._options = options
	}

	/// Enabled tweak specs for this sign.
	private var _enabledSpecs: [TweakInjectionSpec] {
		(_options.tweakInjections ?? []).filter { $0.enabled }
	}

	/// Bundled document picker fix
	private func _filePickerFixURL() throws -> URL? {
		guard _options.fixFilePicker else { return nil }
		guard let url = Bundle.main.url(forResource: "FilePickerFix", withExtension: "dylib") else {
			throw SigningValidationError(.localized("File picker fix is unavailable"))
		}
		return url
	}

	// The guard must load, including in newly placed
	// extensions. Run last, after all placements and requested dylib removals.
	func injectSandboxEscapeGuard() throws {
		guard let guardURL = Bundle.main.url(forResource: "SandboxEscapeBlock", withExtension: "dylib") else {
			throw SigningValidationError("Block Sandbox Escape: bundled SandboxEscapeBlock.dylib is unavailable.")
		}
		let root = _app.resolvingSymlinksInPath().standardizedFileURL
		let directory = _options.injectFolder == .frameworks ? root.appendingPathComponent("Frameworks") : root
		if directory != root { try SigningBundleFiles.validate(directory, in: root) }
		let resolvedDirectory = directory.resolvingSymlinksInPath().standardizedFileURL
		guard resolvedDirectory.path == root.path || resolvedDirectory.path.hasPrefix(root.path + "/") else {
			throw SigningValidationError("Block Sandbox Escape: guard destination is outside the app.")
		}
		try _fileManager.createDirectoryIfNeeded(at: resolvedDirectory)
		let library = _uniqueDylibDestination(resolvedDirectory.appendingPathComponent(guardURL.lastPathComponent))
		try _fileManager.copyItem(at: guardURL, to: library)
		func inject(into bundle: URL) throws {
			let executable = try SigningBundleFiles.executable(in: bundle)
			let parent = executable.deletingLastPathComponent()
			guard parent.path == root.path || parent.path.hasPrefix(root.path + "/") else {
				throw SigningValidationError("Block Sandbox Escape: \(bundle.lastPathComponent) is outside the app.")
			}
			// Resolve against the image itself, without relying on target-specific rpaths.
			let up = String(repeating: "../", count: parent.pathComponents.count - root.pathComponents.count)
			let relative = library.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
			guard Zsign.injectDyLib(appExecutable: executable.path, with: "@loader_path/\(up)\(relative)", weak: false) else {
				throw SigningValidationError("Block Sandbox Escape: could not inject the guard into \(bundle.lastPathComponent).")
			}
		}
		try inject(into: root)
		// A Watch companion and other embedded apps deploy separately from this dylib.
		for extensionURL in _discoverAppExtensions() {
			try SigningBundleFiles.validate(extensionURL, in: _app)
			try inject(into: extensionURL)
		}
		SigningLog.shared.info(.localized("Injected the sandbox escape guard"), category: "inject")
	}

	/// Jobs move their files, the originals have to stay
	private func _stage(_ file: URL, in directory: URL) throws -> URL {
		guard (try file.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else {
			throw SigningFileHandlerError.appNotFound
		}
		let folder = directory.appendingPathComponent(UUID().uuidString)
		try _fileManager.createDirectoryIfNeeded(at: folder)
		let staged = folder.appendingPathComponent(file.lastPathComponent)
		try _fileManager.copyItem(at: file, to: staged)
		return staged
	}

	/// `Frameworks/` can be absent from apps, so the parent has to exist before the move.
	private func _place(_ url: URL, at destination: URL) throws {
		try SigningBundleFiles.validate(destination, in: _app)
		try _fileManager.createDirectoryIfNeeded(at: destination.deletingLastPathComponent())
		try _fileManager.moveItem(at: url, to: destination)
	}

	/// Suffixes `-2`, `-3`… so two tweaks can ship the same dylib name.
	private func _uniqueDylibDestination(_ destination: URL) -> URL {
		guard _fileManager.fileExists(atPath: destination.path) else { return destination }

		let directory = destination.deletingLastPathComponent()
		let base = destination.deletingPathExtension().lastPathComponent
		let ext = destination.pathExtension

		var index = 2
		var candidate = destination
		repeat {
			candidate = directory.appendingPathComponent("\(base)-\(index).\(ext)")
			index += 1
		} while _fileManager.fileExists(atPath: candidate.path)

		SigningLog.shared.info(.localized("Renamed %1$@ to %2$@ — that name was already taken", arguments: destination.lastPathComponent, candidate.lastPathComponent))
		return candidate
	}

	private func _checkEllekit() async throws {
		let frameworksPath = _app.appendingPathComponent("Frameworks").appendingPathComponent("CydiaSubstrate.framework")
		try SigningBundleFiles.validate(frameworksPath, in: _app)

		func addEllekit() async throws {
			if let ellekitURL = Bundle.main.url(forResource: "ellekit", withExtension: "deb") {
				_ellekit = ellekitURL
			} else {
				Logger.misc.info("ellekit.deb not found in the app bundle")
			}

			try _fileManager.createDirectoryIfNeeded(at: _app.appendingPathComponent("Frameworks"))
		}
		// we should check if CydiaSubstrate.framework exists, if it doesn't
		// just add ellekit
		// experiment_replaceSubstrateWithEllekit:
		// 	for this version, we need to replace CydiaSubstrate.framework with
		//	our own version containing ElleKit
		// other:
		// 	just return if it exists, should work fine
		if _fileManager.fileExists(atPath: frameworksPath.path) {
			if _options.experiment_replaceSubstrateWithEllekit {
				SigningLog.shared.info(.localized("Replacing Substrate with ElleKit"))
				try _fileManager.removeFileIfNeeded(at: frameworksPath)
				try await addEllekit()
			} else {
				return
			}
		} else {
			guard !_enabledSpecs.isEmpty else { return }
			try await addEllekit()
		}
	}

	public func getInputFiles() async throws {
		Logger.misc.info("Attempting to inject")

		let filePickerFix = try _filePickerFixURL()

		if !_options.experiment_replaceSubstrateWithEllekit {
			guard !_enabledSpecs.isEmpty || filePickerFix != nil else { return }
		}

		try await _checkEllekit()

		let baseTmpDir = _fileManager.uniqueTemporaryDirectory("FeatherTweak")
		// All consumers below finish before returning; only files moved into the app survive.
		defer { try? _fileManager.removeItem(at: baseTmpDir) }
		try _fileManager.createDirectoryIfNeeded(at: baseTmpDir)

		if let filePickerFix {
			let names = try await _runJob(
				urls: [try _stage(filePickerFix, in: baseTmpDir)],
				baseTmpDir: baseTmpDir,
				path: .executable_path,
				folder: .frameworks,
				replace: .bundled
			)
			try _injectIntoExtensions(names, targeting: _options.injectIntoExtensions ? .all : .mainOnly, path: .executable_path, folder: .frameworks)
			_logInjected(names, as: .localized("Injected %@", arguments: filePickerFix.lastPathComponent))
		}

		if let _ellekit {
			let names = try await _runJob(
				urls: [try _stage(_ellekit, in: baseTmpDir)],
				baseTmpDir: baseTmpDir,
				path: _options.injectPath,
				folder: _options.injectFolder,
				replace: _tweakReplace
			)
			try _injectIntoExtensions(names, targeting: _options.injectIntoExtensions ? .all : .mainOnly, path: _options.injectPath, folder: _options.injectFolder)
			for name in names {
				_logInjected([name], as: .localized("Injected %@", arguments: name))
			}
		}

		for spec in _enabledSpecs {
			for file in spec.files where file.enabled {
				do {
					try await _processSpecFile(file, baseTmpDir: baseTmpDir)
				} catch {
					_failedNames.insert(file.fileName)
					SigningLog.shared.error(.localized("Failed to inject %@", arguments: file.fileName), category: "inject")
					SigningLog.shared.info(">>> \(error.localizedDescription)", category: "inject")
				}
			}
		}

		if !_failedNames.isEmpty {
			let names = _failedNames.sorted().joined(separator: ", ")
			throw SigningValidationError(.localized("Failed to inject %@", arguments: names))
		}
	}

	/// Stages one tweak file, then places (.appex) or injects it.
	private func _processSpecFile(_ file: TweakInjectionFile, baseTmpDir: URL) async throws {
		let path = file.config.resolvedPath(global: _options.injectPath)
		let folder = file.config.resolvedFolder(global: _options.injectFolder)

		let stagedFile = try _stage(file.fileURL, in: baseTmpDir)

		// App extensions are placed in PlugIns/ and signed with the app, not injected.
		if file.fileType == .appex || stagedFile.pathExtension.lowercased() == "appex" {
			try _handleAppex(at: stagedFile)
			SigningLog.shared.info(.localized("Placed extension %@", arguments: file.fileName), category: "inject")
			return
		}

		let names = try await _runJob(
			urls: [stagedFile],
			baseTmpDir: baseTmpDir,
			path: path,
			folder: folder,
			replace: _tweakReplace,
			intoMainApp: file.config.loadsInMainApp
		)
		if !file.config.loadsInMainApp, file.config.frameworks.isEmpty, file.config.targeting == .all, _discoverAppExtensions().isEmpty {
			throw SigningValidationError(.localized("Failed to inject %@", arguments: file.fileName))
		}
		try _injectIntoExtensions(names, targeting: file.config.targeting, path: path, folder: folder)
		try _injectIntoFrameworks(names, frameworks: file.config.frameworks, folder: folder)
		_logInjected(names, as: .localized("Injected %@", arguments: file.fileName))
	}

	private func _logInjected(_ names: [String], as message: String) {
		guard _failedNames.isDisjoint(with: names) else { return }
		SigningLog.shared.info(message, category: "inject")
	}

	// MARK: - App extensions (.appex)

	/// Drops an appex into PlugIns/ and rewrites its bundle id under the host app id so iOS
	/// accepts it and zsign signs it with the bundle (same path as an in-IPA appex).
	private func _handleAppex(at url: URL) throws {
		let pluginsDir = _app.appendingPathComponent("PlugIns")
		try SigningBundleFiles.validate(pluginsDir, in: _app)

		var destination = pluginsDir.appendingPathComponent(url.lastPathComponent)
		// Avoid clobbering an extension the app already ships with that exact name.
		if _fileManager.fileExists(atPath: destination.path) {
			let base = url.deletingPathExtension().lastPathComponent
			destination = pluginsDir.appendingPathComponent("\(base)-\(UUID().uuidString.prefix(6)).appex")
		}
		try _place(url, at: destination)
		try _rewriteAppexBundleId(at: destination)
	}

	/// Sets the appex `CFBundleIdentifier` to `<hostId>.<suffix>` (required parent/child);
	/// host id is the app's final Info.plist id, already written by `SigningHandler`.
	private func _rewriteAppexBundleId(at appex: URL) throws {
		let infoURL = appex.appendingPathComponent("Info.plist")
		try SigningBundleFiles.validate(infoURL, in: _app)
		guard
			let info = NSDictionary(contentsOf: infoURL)?.mutableCopy() as? NSMutableDictionary
		else { throw SigningFileHandlerError.infoPlistNotFound }

		let hostId = _options.appIdentifier
			?? (NSDictionary(contentsOf: _app.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String)
		guard let hostId, !hostId.isEmpty else { throw SigningFileHandlerError.infoPlistNotFound }

		let rawSuffix = appex.deletingPathExtension().lastPathComponent
		let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
		var suffix = String(rawSuffix.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
		while suffix.contains("--") { suffix = suffix.replacingOccurrences(of: "--", with: "-") }
		suffix = suffix.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
		if suffix.isEmpty { suffix = "extension" }

		info["CFBundleIdentifier"] = "\(hostId).\(suffix)"
		try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: infoURL, options: .atomic)
		Logger.misc.info("Placed app extension \(appex.lastPathComponent) as \(hostId).\(suffix)")
	}

	// MARK: - Job pipeline

	/// Places each input and injects it into the main binary, returns the dylib names for the other targets
	private func _runJob(
		urls: [URL],
		baseTmpDir: URL,
		path: Options.InjectPath,
		folder: Options.InjectFolder,
		replace: _Replace,
		intoMainApp: Bool = true
	) async throws -> [String] {
		var inputs: [URL] = []
		for url in urls {
			if url.pathExtension.lowercased() == "deb" {
				let directories = try await _handleDeb(at: url, baseTmpDir: baseTmpDir)
				let files = try await _collectFromDirectories(directories)
				guard !files.isEmpty else { throw SigningValidationError(.localized("Failed to inject %@", arguments: url.lastPathComponent)) }
				inputs += files
			} else {
				inputs.append(url)
			}
		}
		return try await _handleExtractedContents(at: inputs, path: path, folder: folder, replace: replace, intoMainApp: intoMainApp)
	}

	// MARK: - Inject (main binary)

	// Inject imported dylib into the main binary; returns injected name.
	@discardableResult
	private func _handleDylib(
		at url: URL,
		path: Options.InjectPath,
		folder: Options.InjectFolder,
		replace: _Replace,
		intoMainApp: Bool
	) async throws -> String {
		var destinationURL = _app
		var injectFolder = folder

		// check for "/Frameworks/", then append the destinationUrl
		if folder == .frameworks {
			destinationURL = destinationURL.appendingPathComponent("Frameworks")
		}

		// We check for "@rpath" and "/Frameworks/", if they're both enabled force
		// the inject folder to be root "/" instead, as the @rpath is already in
		// frameworks
		if path == .rpath && folder == .frameworks {
			injectFolder = .root
		}

		let name = url.lastPathComponent
		if replace != .keep, !_placedNames.contains(name), try InjectedDylibs(app: _app).remove(named: name, numbered: replace == .bundled) {
			SigningLog.shared.info(.localized("Replaced the existing %@", arguments: name), category: "inject")
		}
		destinationURL = _uniqueDylibDestination(destinationURL.appendingPathComponent(name))
		_placedNames.insert(destinationURL.lastPathComponent)

		try _place(url, at: destinationURL)

		// change paths because some tweaks hardlink, which is not ideal.
		_ = Zsign.changeDylibPath(
			appExecutable: destinationURL.path,
			for: "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate",
			with: "@rpath/CydiaSubstrate.framework/CydiaSubstrate"
		)
		// inject if there's a valid app main executable
		if intoMainApp, !Zsign.injectDyLib(
			appExecutable: try SigningBundleFiles.executable(in: _app).path,
			with: "\(path.rawValue)\(injectFolder.rawValue)\(destinationURL.lastPathComponent)"
		) {
			_failedNames.insert(destinationURL.lastPathComponent)
			SigningLog.shared.error(.localized("Failed to inject %@", arguments: destinationURL.lastPathComponent), category: "inject")
		}

		return destinationURL.lastPathComponent
	}

	// Inject imported framework dir (main binary only).
	private func _handleDylib(framework: URL, intoMainApp: Bool) async throws -> String {
		let fexe = try SigningBundleFiles.executable(in: framework)

		_ = Zsign.changeDylibPath(
			appExecutable: fexe.path,
			for: "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate",
			with: "@rpath/CydiaSubstrate.framework/CydiaSubstrate"
		)
		let name = "\(framework.lastPathComponent)/\(fexe.lastPathComponent)"
		if intoMainApp {
			let executable = try SigningBundleFiles.executable(in: _app)
			_report(Zsign.injectDyLib(appExecutable: executable.path, with: "@executable_path/Frameworks/\(name)"), name, in: _app)
		}
		return name
	}

	// Handle extracted deb contents (dylibs, frameworks, bundles). Returns injected dylib names.
	private func _handleExtractedContents(
		at urls: [URL],
		path: Options.InjectPath,
		folder: Options.InjectFolder,
		replace: _Replace,
		intoMainApp: Bool
	) async throws -> [String] {
		var collected: [String] = []
		for url in urls {
			switch url.pathExtension.lowercased() {
			case "dylib":
				collected.append(try await _handleDylib(at: url, path: path, folder: folder, replace: replace, intoMainApp: intoMainApp))
			case "framework":
				let destinationURL = _app.appendingPathComponent("Frameworks").appendingPathComponent(url.lastPathComponent)
				try _place(url, at: destinationURL)
				collected.append(try await _handleDylib(framework: destinationURL, intoMainApp: intoMainApp))
			case "bundle":
				let destinationURL = _app.appendingPathComponent(url.lastPathComponent)
				try _place(url, at: destinationURL)
			default:
				throw TweakHandlerError.unsupportedFileExtension(url.pathExtension)
			}
		}
		return collected
	}

	// MARK: - deb extraction

	private func _handleDeb(at url: URL, baseTmpDir: URL) async throws -> [URL] {
		try await DebArchive.extractData(from: url, into: baseTmpDir.appendingPathComponent(UUID().uuidString))
	}

	// Read extracted deb directories, locate all necessary contents to copy over to the .app
	private func _collectFromDirectories(_ urls: [URL]) async throws -> [URL] {
		enum DirectoryType: String {
			case frameworks = "Frameworks"
			case dynamicLibraries = "MobileSubstrate/DynamicLibraries"
			case applicationSupport = "Application Support"
		}

		let directoryPaths: [DirectoryType: [String]] = [
			.frameworks: ["Library/Frameworks/", "var/jb/Library/Frameworks/"],
			.dynamicLibraries: ["Library/MobileSubstrate/DynamicLibraries/", "var/jb/Library/MobileSubstrate/DynamicLibraries/"],
			.applicationSupport: ["Library/Application Support/", "var/jb/Library/Application Support/"]
		]

		var result: [URL] = []

		for baseURL in urls {
			for (directoryType, paths) in directoryPaths {
				for path in paths {
					let directoryURL = baseURL.appendingPathComponent(path)

					guard _fileManager.fileExists(atPath: directoryURL.path) else {
						Logger.misc.warning("Directory does not exist: \(directoryURL.path). Skipping.")
						continue
					}

					switch directoryType {
					case .dynamicLibraries:
						result.append(contentsOf: try await _locateDylibFiles(in: directoryURL))
					case .frameworks:
						result.append(contentsOf: try await _locateFrameworkDirectories(in: directoryURL))
					case .applicationSupport:
						result.append(contentsOf: try await _searchForBundles(in: directoryURL))
					}
				}
			}
		}

		return result
	}

	// MARK: - Extension targeting

	// Discovers all .appex bundles in the app's PlugIns and Extensions directories
	private func _discoverAppExtensions() -> [URL] {
		AppExtensionEnumerator.appexBundles(in: _app)
	}

	private func _injectIntoExtensions(
		_ dylibNames: [String],
		targeting: ExtensionTargeting,
		path: Options.InjectPath,
		folder: Options.InjectFolder
	) throws {
		guard !dylibNames.isEmpty else { return }

		let targets: [URL]
		switch targeting {
		case .mainOnly:
			return
		case .all:
			targets = _discoverAppExtensions()
		case .selected(let names):
			targets = _discoverAppExtensions().filter { names.contains($0.lastPathComponent) }
			_reportMissing(names, in: targets, for: dylibNames)
		}

		guard !targets.isEmpty else {
			Logger.misc.info("No matching app extensions found for injection")
			return
		}

		Logger.misc.info("Injecting into \(targets.count) app extension(s)")

		for extensionURL in targets {
			try SigningBundleFiles.validate(extensionURL, in: _app)
			let executable = try SigningBundleFiles.executable(in: extensionURL)
			for dylibName in dylibNames {
				_injectIntoExtension(extensionURL: extensionURL, extensionExecutable: executable, dylibName: dylibName, path: path, folder: folder)
			}
		}
	}

	// Injects a dylib into an extension's executable
	private func _injectIntoExtension(
		extensionURL: URL,
		extensionExecutable: URL,
		dylibName: String,
		path: Options.InjectPath,
		folder: Options.InjectFolder
	) {
		// Framework load-names always resolve inside Frameworks/, regardless of inject folder.
		let isFramework = dylibName.contains(".framework/")

		var injectFolder = folder
		if path == .rpath && folder == .frameworks {
			injectFolder = .root
		}

		let injectPath: String
		if path == .rpath {
			injectPath = "@rpath/\(dylibName)"
		} else if isFramework || injectFolder == .frameworks {
			injectPath = "@executable_path/../../Frameworks/\(dylibName)"
		} else {
			injectPath = "@executable_path/../../\(dylibName)"
		}

		let success = Zsign.injectDyLib(
			appExecutable: extensionExecutable.path,
			with: injectPath
		)

		_report(success, dylibName, in: extensionURL)
	}

	private func _injectIntoFrameworks(_ dylibNames: [String], frameworks: [String], folder: Options.InjectFolder) throws {
		guard !frameworks.isEmpty else { return }

		let targets = AppExtensionEnumerator.frameworks(in: _app).filter { frameworks.contains($0.lastPathComponent) }
		_reportMissing(frameworks, in: targets, for: dylibNames)

		for framework in targets {
			try SigningBundleFiles.validate(framework, in: _app)
			let executable = try SigningBundleFiles.executable(in: framework)

			for name in dylibNames where !name.hasPrefix(framework.lastPathComponent + "/") {
				let isBeside = folder == .frameworks || name.contains(".framework/")
				// Extensions can load the same framework, where @executable_path is a different folder
				let path = (isBeside ? "@loader_path/../" : "@loader_path/../../") + name
				_report(Zsign.injectDyLib(appExecutable: executable.path, with: path), name, in: framework)
			}
		}
	}

	/// Targets can be removed by other options in the same sign
	private func _reportMissing(_ names: [String], in targets: [URL], for dylibNames: [String]) {
		for name in Set(names).subtracting(targets.map(\.lastPathComponent)) {
			for dylibName in dylibNames { _report(false, dylibName, in: _app.appendingPathComponent(name)) }
		}
	}

	private func _report(_ success: Bool, _ dylibName: String, in target: URL) {
		guard !success else {
			Logger.misc.info("Injected \(dylibName) into \(target.lastPathComponent)")
			return
		}
		_failedNames.insert(dylibName)
		SigningLog.shared.error(.localized("Failed to inject %1$@ into %2$@", arguments: dylibName, target.lastPathComponent), category: "inject")
	}
}

// MARK: - Find correct files in debs
extension TweakHandler {
	private func _searchForBundles(in directory: URL) async throws -> [URL] {
		let fileManager = FileManager.default
		let allFiles = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])

		let bundleDirectories = allFiles.filter { url in
			let attributes = try? fileManager.attributesOfItem(atPath: url.path)
			let isSymlink = attributes?[.type] as? FileAttributeType == .typeSymbolicLink
			return url.pathExtension.lowercased() == "bundle" && url.hasDirectoryPath && !isSymlink
		}

		var result: [URL] = bundleDirectories

		let directoriesToSearch = allFiles.filter { url in
			let attributes = try? fileManager.attributesOfItem(atPath: url.path)
			let isSymlink = attributes?[.type] as? FileAttributeType == .typeSymbolicLink
			return url.hasDirectoryPath && !bundleDirectories.contains(url) && !isSymlink
		}

		for dirURL in directoriesToSearch {
			result.append(contentsOf: try await _searchForBundles(in: dirURL))
		}

		return result
	}

	private func _locateDylibFiles(in directory: URL) async throws -> [URL] {
		let fileManager = FileManager.default
		let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [])

		return files.filter { url in
			let attributes = try? fileManager.attributesOfItem(atPath: url.path)
			let isSymlink = attributes?[.type] as? FileAttributeType == .typeSymbolicLink
			return url.pathExtension.lowercased() == "dylib" && !isSymlink
		}
	}

	private func _locateFrameworkDirectories(in directory: URL) async throws -> [URL] {
		let fileManager = FileManager.default
		let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])

		return files.filter { url in
			let attributes = try? fileManager.attributesOfItem(atPath: url.path)
			let isSymlink = attributes?[.type] as? FileAttributeType == .typeSymbolicLink
			return url.pathExtension.lowercased() == "framework" && url.hasDirectoryPath && !isSymlink
		}
	}
}

enum TweakHandlerError: Error {
	case unsupportedFileExtension(String)
}
