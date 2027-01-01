//
//  BackupManager.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import CryptoKit

struct BackupComponents: OptionSet, Hashable, Codable {
	let rawValue: Int

	static let certificates = BackupComponents(rawValue: 1 << 0)
	static let sources = BackupComponents(rawValue: 1 << 1)
	static let settings = BackupComponents(rawValue: 1 << 2)
	static let tweaks = BackupComponents(rawValue: 1 << 3)

	static let ordered: [BackupComponents] = [.certificates, .sources, .settings, .tweaks]

	init(rawValue: Int) { self.rawValue = rawValue }

	init(from decoder: Decoder) throws {
		rawValue = try decoder.singleValueContainer().decode(Int.self)
	}

	func encode(to encoder: Encoder) throws {
		var container = encoder.singleValueContainer()
		try container.encode(rawValue)
	}

	var title: String {
		switch self {
		case .certificates: .localized("Certificates")
		case .sources: .localized("Sources")
		case .settings: .localized("Settings")
		case .tweaks: .localized("Tweaks")
		default: ""
		}
	}

	var icon: String {
		switch self {
		case .certificates: "checkmark.seal"
		case .sources: "globe.desk"
		case .settings: "gear"
		case .tweaks: "wrench.and.screwdriver"
		default: "questionmark"
		}
	}
}

struct BackupManifest: Codable {
	static let nativeFormat = "RyukSign.NativeBackup"
	var format: String?
	var version: Int
	var createdAt: Date
	var appVersion: String
	var contents: BackupComponents?
	var includesTweaks: Bool?
	var counts: [String: Int]?
	var selectedCertUUID: String?
	var selfUpdateCertUUID: String?
	var certificates: [Cert]
	var sources: [Source]

	struct Cert: Codable {
		var uuid: String
		var nickname: String?
		var password: String?
		var expiration: Date
		var ppq: Bool
	}

	struct Source: Codable {
		var identifier: String
		var name: String?
		var url: URL
		var iconURL: URL?
	}

	func validateCertificateIdentifiers() throws {
		var seen = Set<UUID>()
		for certificate in certificates {
			guard let uuid = UUID(uuidString: certificate.uuid),
				uuid.uuidString.caseInsensitiveCompare(certificate.uuid) == .orderedSame,
				seen.insert(uuid).inserted else {
				throw CocoaError(.fileReadCorruptFile, userInfo: [
					NSLocalizedDescriptionKey: "The backup contains an invalid or duplicate certificate ID."
				])
			}
		}
	}

	var storedContents: BackupComponents {
		if let contents { return contents }
		var inferred: BackupComponents = [.settings]
		if !certificates.isEmpty { inferred.insert(.certificates) }
		if !sources.isEmpty { inferred.insert(.sources) }
		if includesTweaks == true { inferred.insert(.tweaks) }
		return inferred
	}

	func count(of component: BackupComponents) -> Int? {
		switch component {
		case .certificates: certificates.count
		case .sources: sources.count
		default: counts?[String(component.rawValue)]
		}
	}
}

private final class BackupWorkspace {
	let url: URL

	init() throws {
		url = FileManager.default.uniqueTemporaryDirectory("RyukBackupWork")
		try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
	}

	deinit { try? FileManager.default.removeItem(at: url) }
}

final class StagedBackup {
	private let work: BackupWorkspace
	let url: URL

	init(copying source: URL) throws {
		guard source.pathExtension.lowercased() != "featherbackup" else { throw BackupManager.Failure.nonNative }
		work = try BackupWorkspace()
		url = work.url.appendingPathComponent("input.ryukbackup")
		let scoped = source.startAccessingSecurityScopedResource()
		defer { if scoped { source.stopAccessingSecurityScopedResource() } }
		guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
			throw BackupManager.Failure.nonNative
		}
		try FileManager.default.copyItem(at: source, to: url)
	}
}

struct BackupItemID: Hashable {
	enum Key: Hashable {
		case certificate(UUID), source(Int), setting(String), tweak(UUID)

		var component: BackupComponents {
			switch self {
			case .certificate: .certificates
			case .source: .sources
			case .setting: .settings
			case .tweak: .tweaks
			}
		}
	}
	let inspection: UUID
	let key: Key
}

struct BackupInspection: Identifiable {
	struct Item: Identifiable {
		let id: BackupItemID
		let title: String
		let settingGroup: BackupManager.SettingGroup?
	}
	let id: UUID
	let manifest: BackupManifest
	let items: [Item]
	let digest: Data
	fileprivate let staged: StagedBackup
	fileprivate let password: String
	fileprivate let settings: [String: Any]
	fileprivate let tweaks: [ManagedTweak]
	fileprivate let folders: [TweakFolder]
	var contents: BackupComponents { items.reduce(into: BackupComponents()) { $0.insert($1.id.key.component) } }
}

typealias BackupArchive = BackupInspection

struct BackupRestoreSummary {
	private(set) var restored: BackupComponents = []
	private var _added: [BackupComponents: Int] = [:]
	private var _skipped: [BackupComponents: Int] = [:]

	mutating func record(_ component: BackupComponents, added: Int, skipped: Int) {
		restored.insert(component)
		_added[component] = added
		_skipped[component] = max(0, skipped)
	}

	var lines: [String] {
		BackupComponents.ordered.compactMap { component in
			guard restored.contains(component) else { return nil }
			let added = _added[component] ?? 0
			let skipped = _skipped[component] ?? 0
			return skipped > 0
			? .localized("%@: %lld added, %lld skipped", arguments: component.title, added, skipped)
			: .localized("%@: %lld added", arguments: component.title, added)
		}
	}
}

@MainActor
final class BackupManager {
	static let shared = BackupManager()
	private let _fm = FileManager.default

	enum Failure: LocalizedError {
		case empty, nonNative, drift, selection, unsafeFile

		var errorDescription: String? {
			switch self {
			case .empty: .localized("Nothing to back up.")
			case .nonNative: .localized("Only RyukSign native backups with a supported manifest version can be restored.")
			case .drift: .localized("The inspected backup changed or disappeared. Open it again.")
			case .selection: .localized("The selection does not belong to this backup.")
			case .unsafeFile: .localized("The backup contains an invalid file or item.")
			}
		}
	}

	private static let _settingPrefixes: [String: [(group: SettingGroup, policy: SettingPolicy, keys: Set<String>)]] = [
		"Feather.": [
			(.appearance, .preference, ["backgroundDownloadHeaderStartState", "downloadDisplayMode", "downloadHeaderState", "downloadOverlayTheme",
				"dynamicOverlaySize", "hiddenMenuActions", "shouldChangeIconsBasedOffStyle", "shouldTintIcons", "showDownloadHeaderInSourcesTab",
				"showLibraryUpdateBadge", "showSourcesUpdateBadge", "showTweaksTab", "storeCellAppearance", "tabBarPreferences",
				"tabCustomization", "userInterfaceStyle", "userTintColor"]),
			(.library, .preference, ["autoSignAfterImport", "clearCacheAfterInstall", "compressionLevel", "deleteAppAfterInstall", "installationMethod",
				"ipFix", "library.collapseImported", "library.collapseSigned", "replaceOlderOnImport", "replaceSameVersion",
				"replaceSignedCopies", "serverMethod", "sortAscending", "sortOptionRawValue", "storageSort", "tweakSort", "useShareSheetForArchiving"]),
			(.sources, .preference, ["selfUpdateAutoCheck", "selfUpdateIgnored", "selfUpdateMethod", "shouldStar",
				"sourcesShowUpdatesAsTab", "sourcesTabShowAllReposDirectly"]),
			(.sources, .skippedUpdates, ["skippedUpdateBundleIDs"])
		],
		"RyukSign.": [
			(.appearance, .preference, ["appearance"]),
			(.library, .preference, ["archiveBackend", "autoShowSigningLogs", "cleansApps", "filesSort", "cleanupNewerVersions", "cleanupOlderVersions", "cleanupSameVersion",
				"detectFailedInstalls", "libraryShowsUpdates", "olderVersionsAfterInstall", "olderVersionsScope", "useLastExportLocation"]),
			(.library, .alwaysRemove, ["alwaysRemove"]),
			(.sources, .preference, ["cacheSources", "checkUpdatesOnLaunch", "github.showPrereleases",
				"curatedCatalog", "premiumFilter.mode", "premiumFilter.limit", "premiumFilter.since",
				"groupUpdatesByApp", "showsUpdateAll", "sourceRefresh", "sourcesCombinedNews", "sourcesShowAppCount",
				"sourcesSort", "sourcesSortAscending", "updateSingleSourceDirectly", "updateToNewest"]),
			(.sources, .sourceIdentifiers, ["favoriteSources", "excludedSourceIdentifiers"]),
			(.sources, .sourceFilters, ["sourceFilters"]),
			(.sources, .hiddenApps, ["hiddenApps"]),
			(.sources, .updatePins, ["updatePins"]),
			(.sources, .gitHubRepositories, ["githubRepositories"])
		]
	]

	private enum SettingPolicy {
		case preference, skippedUpdates, alwaysRemove, sourceIdentifiers, sourceFilters, hiddenApps, updatePins, gitHubRepositories
	}

	enum SettingGroup: CaseIterable {
		case appearance, library, sources

		var title: String {
			switch self {
			case .appearance: .localized("Appearance")
			case .library: .localized("Library & Installation")
			case .sources: .localized("Sources & Updates")
			}
		}
	}

	private static func setting(for key: String) -> (group: SettingGroup, policy: SettingPolicy)? {
		for (prefix, rules) in _settingPrefixes where key.hasPrefix(prefix) {
			let suffix = String(key.dropFirst(prefix.count))
			return rules.first { $0.keys.contains(suffix) }.map { ($0.group, $0.policy) }
		}
		return nil
	}

	static func isBackupableSettingKey(_ key: String) -> Bool {
		setting(for: key) != nil
	}

	func availableComponents() -> (components: BackupComponents, counts: [BackupComponents: Int]) {
		let counts: [BackupComponents: Int] = [
			.certificates: Storage.shared.getAllCertificates().count,
			.sources: Self.exportableSources().count,
			.tweaks: TweakManager.shared.tweaks.count,
			.settings: Self.safeSettings(Self.savedSettings).count,
		]
		var components: BackupComponents = []
		for (component, count) in counts where count > 0 { components.insert(component) }
		return (components, counts)
	}

	static func exportableSources() -> [BackupManifest.Source] {
		(try? backupClassification().manifestSources) ?? []
	}

	private static func backupClassification() throws -> SourceClassification {
		let verified = SourcesViewModel.shared.anonymousEndpoints
		return try Storage.shared.withClassifiedSources { rows, denied in
			var classification = SourceClassification(rows: rows, denied: denied)
			classification.requireAnonymousProviders(verified)
			return classification
		}
	}

	private static var savedSettings: [String: Any] {
		let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
		var settings = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
		if settings["signing_options"] != nil {
			settings["RyukSign.alwaysRemove"] = OptionsManager.shared.options.alwaysRemove
		}
		return settings
	}

	static func safeSettings(_ input: [String: Any], restoring: Bool = false) -> [String: Any] {
		lazy var classification = try? backupClassification()
		func allowed(_ field: String) -> Bool {
			classification?.restrictedIdentifier(field, exporting: !restoring) == false
		}
		var settings: [String: Any] = [:]
		for (key, value) in input {
			guard let rule = setting(for: key) else { continue }
			switch rule.policy {
			case .preference:
				settings[key] = value
			case .skippedUpdates:
				guard classification != nil, let ids = value as? [String] else { continue }
				settings[key] = ids.filter(allowed)
			case .sourceFilters:
				guard let classification, let data = value as? Data, let filters = try? JSONDecoder().decode([SourceFilter].self, from: data) else { continue }
				let clean = filters.filter { filter in
					filter.sources.allSatisfy { allowed($0) && (restoring || classification.ordinaryIdentifiers.contains($0)) }
						&& filter.keywords.allSatisfy(allowed)
				}
				settings[key] = try? JSONEncoder().encode(clean)
			case .hiddenApps:
				guard let classification else { continue }
				settings[key] = (value as? [String])?.filter { key in
					let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
					guard !parts.isEmpty, parts.allSatisfy(allowed) else { return false }
					return parts.count == 1 || restoring || classification.ordinaryIdentifiers.contains(parts[0])
				}
			case .alwaysRemove:
				settings[key] = (value as? [String])?.filter { !$0.isEmpty && $0.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\\0")) == nil }
			case .updatePins:
				guard let classification, let data = value as? Data, let pins = try? JSONDecoder().decode([String: AppOrigin].self, from: data) else { continue }
				let clean = pins.filter { key, pin in
					guard let source = pin.source, restoring || classification.ordinaryIdentifiers.contains(source) else { return false }
					return [key, source, pin.appID, pin.name, pin.version, pin.downloadURL?.absoluteString, pin.expectation?.bundleIdentifier]
						.compactMap { $0 }.allSatisfy(allowed)
				}
				settings[key] = try? JSONEncoder().encode(clean)
			case .sourceIdentifiers:
				guard let classification else { continue }
				settings[key] = (value as? [String])?.filter { id in
					allowed(id) && (restoring || classification.ordinaryIdentifiers.contains(id))
				}
			case .gitHubRepositories:
				guard let classification else { continue }
				settings[key] = (value as? [String])?.filter { entry in
					guard let repo = try? GitHubRepository(entry), restoring || classification.anonymousGitHubRepoIDs.contains(repo.id) else { return false }
					return [entry, repo.id, repo.source].allSatisfy(allowed)
				}
			}
		}
		return settings
	}

	func makeBackup(password: String, components: BackupComponents) async throws -> URL {
		try Task.checkCancellation()
		let work = try BackupWorkspace()
		defer { withExtendedLifetime(work) {} }
		let staging = work.url.appendingPathComponent("RyukSign")
		try _fm.createDirectory(at: staging, withIntermediateDirectories: false)

		var written: BackupComponents = []
		var counts: [String: Int] = [:]
		var certEntries: [BackupManifest.Cert] = []
		var sources: [BackupManifest.Source] = []
		var selectedUUID: String?
		var selfUpdateUUID: String?

		if components.contains(.certificates) {
			let certs = Storage.shared.getAllCertificates()
			for cert in certs {
				guard let uuid = cert.uuid else { continue }
				guard UUID(uuidString: uuid)?.uuidString.lowercased() == uuid.lowercased() else { throw Failure.unsafeFile }
				let dst = staging.appendingPathComponent("certs").appendingPathComponent(uuid)
				try Self.stageProfiles(from: _fm.certificates(uuid), to: dst)
				certEntries.append(.init(
					uuid: uuid,
					nickname: cert.nickname,
					expiration: cert.expiration ?? Date(),
					ppq: cert.ppQCheck
				))
			}

			let saved = Self.savedSettings
			func reference(_ uuidKey: String, _ indexKey: String) -> String? {
				if let uuid = saved[uuidKey] as? String {
					return certEntries.first { $0.uuid.caseInsensitiveCompare(uuid) == .orderedSame }?.uuid
				}
				guard let index = saved[indexKey] as? Int, certs.indices.contains(index) else { return nil }
				return certs[index].uuid
			}
			selectedUUID = reference(Storage.selectedCertUUIDKey, Storage.selectedCertIndexKey)
			selfUpdateUUID = reference(Storage.selfUpdateCertUUIDKey, Storage.selfUpdateCertIndexKey)
			if !certEntries.isEmpty { written.insert(.certificates) }
		}

		if components.contains(.sources) {
			sources = Self.exportableSources()
			if !sources.isEmpty { written.insert(.sources) }
		}

		if components.contains(.settings) {
			let settings = Self.safeSettings(Self.savedSettings)
			if !settings.isEmpty {
				let data = try PropertyListSerialization.data(fromPropertyList: settings, format: .binary, options: 0)
				try data.write(to: staging.appendingPathComponent("settings.plist"))
				counts[String(BackupComponents.settings.rawValue)] = settings.count
				written.insert(.settings)
			}
		}

		if components.contains(.tweaks), !TweakManager.shared.tweaks.isEmpty {
			try Self.stageTweaks(TweakManager.shared.tweaks, folders: TweakManager.shared.folders,
				from: _fm.tweaksLibrary, to: staging.appendingPathComponent("tweaks"))
			counts[String(BackupComponents.tweaks.rawValue)] = TweakManager.shared.tweaks.count
			written.insert(.tweaks)
		}

		guard !written.isEmpty else { throw Failure.empty }

		let manifest = BackupManifest(
			format: BackupManifest.nativeFormat,
			version: 3,
			createdAt: Date(),
			appVersion: Bundle.main.version,
			contents: written,
			includesTweaks: written.contains(.tweaks),
			counts: counts,
			selectedCertUUID: selectedUUID,
			selfUpdateCertUUID: selfUpdateUUID,
			certificates: certEntries,
			sources: sources
		)
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted]
		try encoder.encode(manifest).write(to: staging.appendingPathComponent("manifest.json"))

		let sealed = work.url.appendingPathComponent("sealed")
		try await Self.pack(staging, sealed: sealed, password: password)
		let verified = try await open(sealed, password: password)
		guard verified.contents == written,
			verified.items.count == certEntries.count + sources.count + counts.values.reduce(0, +)
		else { throw Failure.unsafeFile }

		try Task.checkCancellation()
		let outDir = _fm.uniqueTemporaryDirectory("RyukBackupOut")
		try _fm.createDirectory(at: outDir, withIntermediateDirectories: false)
		do {
			let file = outDir.appendingPathComponent("RyukSign-Backup-\(Self._stamp()).ryukbackup")
			try Task.checkCancellation()
			try _fm.moveItem(at: sealed, to: file)
			return file
		} catch {
			try? _fm.removeItem(at: outDir)
			throw error
		}
	}

	private nonisolated static func pack(_ staging: URL, sealed: URL, password: String) async throws {
		let zip = sealed.deletingLastPathComponent().appendingPathComponent("pack.zip")
		try ZipWriter.write([staging], to: zip)
		try Task.checkCancellation()
		try BackupCrypto.seal(Data(contentsOf: zip), password: password).write(to: sealed)
	}

	func open(_ url: URL, password: String) async throws -> BackupArchive {
		try await open(StagedBackup(copying: url), password: password)
	}

	private nonisolated static func extract(_ bytes: Data, password: String, work: BackupWorkspace) throws -> URL {
		let zip = work.url.appendingPathComponent("input.zip")
		do {
			try BackupCrypto.unseal(bytes, password: password).write(to: zip)
		} catch BackupCrypto.Failure.badFormat { throw Failure.nonNative }
		let fm = FileManager.default
		let dir = work.url.appendingPathComponent("extract")
		try fm.createDirectory(at: dir, withIntermediateDirectories: false)
		try ArchiveExtraction.unzip(zip, to: dir, policy: .userImport, checkpoint: { try Task.checkCancellation() })
		let children = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
		let root: URL
		if children.contains(where: { $0.lastPathComponent == "manifest.json" }) {
			root = dir
		} else if children.count == 1, try type(at: children[0]) == .typeDirectory {
			root = children[0]
		} else { throw Failure.nonNative }
		guard (try? type(at: root.appendingPathComponent("manifest.json"))) == .typeRegular else { throw Failure.nonNative }
		return root
	}

	private nonisolated static func type(at url: URL) throws -> FileAttributeType? {
		try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
	}

	private static func profiles(in directory: URL) throws -> [URL] {
		let profiles = directory.appendingPathComponent("Profiles")
		for parent in [directory.deletingLastPathComponent(), directory, profiles] {
			do {
				guard try type(at: parent) == .typeDirectory else { throw Failure.unsafeFile }
			} catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
				return []
			}
		}
		let files = try FileManager.default.contentsOfDirectory(at: profiles, includingPropertiesForKeys: nil)
		for file in files {
			let stem = file.deletingPathExtension().lastPathComponent
			guard file.pathExtension == "mobileprovision", UUID(uuidString: stem)?.uuidString.lowercased() == stem.lowercased(),
				  try type(at: file) == .typeRegular else { throw Failure.unsafeFile }
		}
		return files
	}

	private static func stageProfiles(from directory: URL, to destination: URL) throws {
		let files = try profiles(in: directory)
		guard !files.isEmpty else { return }
		let folder = destination.appendingPathComponent("Profiles")
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		for file in files {
			try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
		}
	}

	private nonisolated static func inspectedRoot(_ staged: StagedBackup, password: String, work: BackupWorkspace) async throws -> (URL, Data) {
		try Task.checkCancellation()
		let bytes = try Data(contentsOf: staged.url)
		return (try extract(bytes, password: password, work: work), Data(SHA256.hash(data: bytes)))
	}

	func open(_ staged: StagedBackup, password: String) async throws -> BackupInspection {
		let work = try BackupWorkspace()
		defer { withExtendedLifetime(work) {} }
		let (root, digest) = try await Self.inspectedRoot(staged, password: password, work: work)
		let data = try Data(contentsOf: root.appendingPathComponent("manifest.json"))
		guard let manifest = try? JSONDecoder().decode(BackupManifest.self, from: data),
			((1...2).contains(manifest.version) && manifest.format == nil ||
				manifest.version == 3 && manifest.format == BackupManifest.nativeFormat),
			manifest.storedContents.subtracting([.certificates, .sources, .settings, .tweaks]).isEmpty
		else { throw Failure.nonNative }
		try manifest.validateCertificateIdentifiers()
		let id = UUID()
		var items: [BackupInspection.Item] = []
		func append(_ key: BackupItemID.Key, _ title: String, group: SettingGroup? = nil) {
			items.append(.init(id: .init(inspection: id, key: key), title: title, settingGroup: group))
		}
		if manifest.storedContents.contains(.certificates) {
			for cert in manifest.certificates {
				append(.certificate(UUID(uuidString: cert.uuid)!), cert.nickname ?? cert.uuid)
			}
		}
		if manifest.storedContents.contains(.sources) {
			let classification = try Storage.shared.withClassifiedSources(SourceClassification.init)
			for (index, source) in manifest.sources.enumerated() where Self.admits(source, classification) {
				append(.source(index), source.identifier)
			}
		}
		var settings = [String: Any]()
		let plist = root.appendingPathComponent("settings.plist")
		if manifest.storedContents.contains(.settings), _fm.fileExists(atPath: plist.path) {
			guard try Self.type(at: plist) == .typeRegular,
				let dict = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any]
			else { throw Failure.unsafeFile }
			settings = Self.safeSettings(dict, restoring: true)
			for key in settings.keys.sorted() { append(.setting(key), key, group: Self.setting(for: key)?.group) }
		}
		var tweaks: [ManagedTweak] = [], folders: [TweakFolder] = []
		let dir = root.appendingPathComponent("tweaks")
		if manifest.storedContents.contains(.tweaks), _fm.fileExists(atPath: dir.path) {
			guard try Self.type(at: dir) == .typeDirectory else { throw Failure.unsafeFile }
			func load<T: Decodable>(_ name: String) throws -> [T] {
				let file = dir.appendingPathComponent(name)
				guard _fm.fileExists(atPath: file.path) else { return [] }
				guard try Self.type(at: file) == .typeRegular else { throw Failure.unsafeFile }
				return try JSONDecoder().decode([T].self, from: Data(contentsOf: file))
			}
			tweaks = try load("library.json")
			folders = try load("folders.json")
			guard Set(tweaks.map(\.id)).count == tweaks.count else { throw Failure.unsafeFile }
			for tweak in tweaks {
				guard tweak.versions.allSatisfy({ $0.componentSize.isValid }) else { throw Failure.unsafeFile }
				append(.tweak(tweak.id), tweak.name)
			}
		}
		try Task.checkCancellation()
		return BackupInspection(id: id, manifest: manifest, items: items, digest: digest, staged: staged,
			password: password, settings: settings, tweaks: tweaks, folders: folders)
	}

	private static func admits(_ source: BackupManifest.Source, _ classification: SourceClassification) -> Bool {
		!classification.restricted(source.url) && !classification.restrictedIdentifier(source.identifier) &&
			!RyukSignAPI.isPremiumSource(source.url)
	}

	private nonisolated static func stageTweaks(_ tweaks: [ManagedTweak], folders: [TweakFolder], from src: URL, to dst: URL) throws {
		let fm = FileManager.default
		func copy(_ input: URL, _ output: URL) throws {
			try Task.checkCancellation()
			guard !["p12", "pfx", "pem", "key", "mobileprovision"].contains(input.pathExtension.lowercased()) else { throw Failure.unsafeFile }
			switch try type(at: input) {
			case .typeRegular: try fm.copyItem(at: input, to: output)
			case .typeDirectory:
				try fm.createDirectory(at: output, withIntermediateDirectories: false)
				for child in try fm.contentsOfDirectory(at: input, includingPropertiesForKeys: nil) {
					try copy(child, output.appendingPathComponent(child.lastPathComponent))
				}
			default: throw Failure.unsafeFile
			}
		}
		guard try type(at: src) == .typeDirectory else { throw Failure.unsafeFile }
		try fm.createDirectory(at: dst, withIntermediateDirectories: false)
		for tweak in tweaks {
			let input = src.appendingPathComponent(tweak.id.uuidString)
			guard try type(at: input) == .typeDirectory else { throw Failure.unsafeFile }
			for version in tweak.versions {
				let files = input.appendingPathComponent(version.id.uuidString)
				guard try type(at: files) == .typeDirectory else { throw Failure.unsafeFile }
				let output = dst.appendingPathComponent(tweak.id.uuidString).appendingPathComponent(version.id.uuidString)
				try fm.createDirectory(at: output, withIntermediateDirectories: true)
				for component in version.components {
					let name = component.fileName
					guard !name.isEmpty, name != ".", name != "..", name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\\0")) == nil,
						TweakFileType(fileExtension: (name as NSString).pathExtension) != .other
					else { throw Failure.unsafeFile }
					try copy(files.appendingPathComponent(name), output.appendingPathComponent(name))
				}
			}
		}
		try JSONEncoder().encode(tweaks).write(to: dst.appendingPathComponent("library.json"))
		let related = Set(tweaks.compactMap(\.folderId))
		try JSONEncoder().encode(folders.filter { related.contains($0.id) }).write(to: dst.appendingPathComponent("folders.json"))
	}

	func restore(_ archive: BackupArchive, components: BackupComponents) throws -> BackupRestoreSummary {
		let selection = Set(archive.items.filter { components.contains($0.id.key.component) }.map(\.id))
		return try apply(archive, prepared: Self.prepare(archive, selection), wanted: components.intersection(archive.manifest.storedContents))
	}

	nonisolated func restore(_ archive: BackupInspection, selected: Set<BackupItemID>) async throws -> BackupRestoreSummary {
		guard selected.isSubset(of: Set(archive.items.map(\.id))) else { throw Failure.selection }
		let wanted = selected.reduce(into: BackupComponents()) { $0.insert($1.key.component) }
		let prepared = try Self.prepare(archive, selected)
		return try await apply(archive, prepared: prepared, wanted: wanted)
	}

	private struct PreparedRestore {
		let work: BackupWorkspace
		let root: URL
		let keys: Set<BackupItemID.Key>
		let tweaksDir: URL
		let tweakCount: Int
	}

	private nonisolated static func prepare(_ archive: BackupInspection, _ selection: Set<BackupItemID>) throws -> PreparedRestore {
		try Task.checkCancellation()
		guard let bytes = try? Data(contentsOf: archive.staged.url), Data(SHA256.hash(data: bytes)) == archive.digest else {
			throw Failure.drift
		}
		let work = try BackupWorkspace()
		let root = try Self.extract(bytes, password: archive.password, work: work)
		let keys = Set(selection.map(\.key))
		let selectedTweaks = archive.tweaks.filter { keys.contains(.tweak($0.id)) }
		let tweaksDir = work.url.appendingPathComponent("selectedTweaks")
		if !selectedTweaks.isEmpty {
			try Self.stageTweaks(selectedTweaks, folders: archive.folders, from: root.appendingPathComponent("tweaks"), to: tweaksDir)
		}
		return PreparedRestore(work: work, root: root, keys: keys, tweaksDir: tweaksDir, tweakCount: selectedTweaks.count)
	}

	private func apply(_ archive: BackupInspection, prepared: PreparedRestore, wanted: BackupComponents) throws -> BackupRestoreSummary {
		defer { withExtendedLifetime(prepared.work) {} }
		let keys = prepared.keys, root = prepared.root
		try Task.checkCancellation()
		try Storage.shared.requireReady()
		defer { NotificationCenter.default.post(name: .init("RyukSign.localPublicationReset"), object: nil) }
		let manifest = archive.manifest
		var summary = BackupRestoreSummary()

		if wanted.contains(.certificates) {
			var added = 0
			var skipped = 0
			let existing = Storage.shared.getAllCertificates()
			// Insert in reverse order so addCertificate's prepend preserves the backed-up manual order.
			let selected = manifest.certificates.filter { keys.contains(.certificate(UUID(uuidString: $0.uuid)!)) }
			for cert in selected.reversed() {
				let certs = root.appendingPathComponent("certs")
				let srcDir = certs.appendingPathComponent(cert.uuid)
				if let installed = existing.first(where: { $0.uuid?.lowercased() == cert.uuid.lowercased() }), let uuid = installed.uuid {
					let extras = try Self.profiles(in: srcDir)
					var changed = false
					if !extras.isEmpty {
						let local = _fm.certificates(uuid)
						_ = try Self.profiles(in: local)
						guard let primary = Storage.shared.getFile(.provision, from: installed),
							  primary.deletingLastPathComponent().path == local.path,
							  try Self.type(at: primary) == .typeRegular else { throw Failure.unsafeFile }
						for file in extras {
							do { try Storage.shared.addProfile(file, to: installed); changed = true }
							catch ProvisioningProfile.Failure.duplicate { continue }
						}
					}
					if changed { added += 1 } else { skipped += 1 }
					continue
				}
				guard manifest.version < 3, (try? Self.type(at: certs)) == .typeDirectory,
					(try? Self.type(at: srcDir)) == .typeDirectory,
					(try? Self.type(at: srcDir.appendingPathComponent("certificate.p12"))) == .typeRegular
				else { skipped += 1; continue }
				let dstDir = _fm.certificates(cert.uuid)
				// Preserve even unregistered recovery files and dangling links already here.
				if _fm.fileExists(atPath: dstDir.path) || (try? _fm.destinationOfSymbolicLink(atPath: dstDir.path)) != nil {
					skipped += 1
					continue
				}
				let staged = prepared.work.url.appendingPathComponent(cert.uuid)
				try _fm.createDirectory(at: staged, withIntermediateDirectories: false)
				for name in ["certificate.p12", "certificate.mobileprovision"] {
					let input = srcDir.appendingPathComponent(name)
					if _fm.fileExists(atPath: input.path) {
						guard try Self.type(at: input) == .typeRegular else { throw Failure.unsafeFile }
						try _fm.copyItem(at: input, to: staged.appendingPathComponent(name))
					}
				}
				try Self.stageProfiles(from: srcDir, to: staged)
				try _fm.createDirectory(at: dstDir.deletingLastPathComponent(), withIntermediateDirectories: true)
				guard try Self.type(at: dstDir.deletingLastPathComponent()) == .typeDirectory else { throw Failure.unsafeFile }
				try _fm.moveItem(at: staged, to: dstDir)
				var saveError: Error?
				Storage.shared.addCertificate(
					uuid: cert.uuid,
					password: cert.password,
					nickname: cert.nickname,
					ppq: cert.ppq,
					expiration: cert.expiration
				) { saveError = $0 }
				if let saveError {
					try? _fm.removeItem(at: dstDir)
					throw saveError
				}
				added += 1
			}
			summary.record(.certificates, added: added, skipped: skipped)

			func installed(_ reference: String?) -> String? {
				guard let reference, let id = UUID(uuidString: reference), keys.contains(.certificate(id)) else { return nil }
				return Storage.shared.getAllCertificates().compactMap(\.uuid).first { UUID(uuidString: $0) == id }
			}
			if let uuid = installed(manifest.selectedCertUUID) {
				Storage.shared.setSelectedCertificate(uuid: uuid)
			}
			if let uuid = installed(manifest.selfUpdateCertUUID) {
				Storage.shared.setSelfUpdateCertificate(uuid: uuid)
			}
		}

		if wanted.contains(.sources) {
			var added = 0
			var skipped = manifest.sources.count - archive.items.filter { $0.id.key.component == .sources }.count
			let classification = try Storage.shared.withClassifiedSources(SourceClassification.init)
			for (index, source) in manifest.sources.enumerated() where keys.contains(.source(index)) {
				guard Self.admits(source, classification), !Storage.shared.sourceExists(source.identifier) else { skipped += 1; continue }
				let icon = source.iconURL.flatMap { classification.restricted($0) ? nil : $0 }
				var saveError: Error?
				Storage.shared.addSource(source.url, name: source.name, identifier: source.identifier, iconURL: icon) { saveError = $0 }
				if let saveError { throw saveError }
				added += 1
			}
			summary.record(.sources, added: added, skipped: skipped)
		}

		if wanted.contains(.settings) {
			var added = 0
			for (key, value) in Self.safeSettings(archive.settings, restoring: true) where keys.contains(.setting(key)) {
				if key == "RyukSign.alwaysRemove", let names = value as? [String] {
					OptionsManager.shared.options.alwaysRemove = names
					OptionsManager.shared.saveOptions()
				} else {
					UserDefaults.standard.set(value, forKey: key)
				}
				added += 1
			}
			AppUpdateChecker.shared.reloadPreferences()
			if ["RyukSign.sourceFilters","RyukSign.hiddenApps","RyukSign.curatedCatalog"].contains(where: { keys.contains(.setting($0)) }) {
				SourceCollections.shared.reloadFilters()
			}
			summary.record(.settings, added: added, skipped: 0)
		}

		if prepared.tweakCount > 0 {
			let added = try TweakManager.shared.mergeFromBackup(tweaksDir: prepared.tweaksDir)
			summary.record(.tweaks, added: added, skipped: prepared.tweakCount - added)
		}

		return summary
	}

	private static func _stamp() -> String {
		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.dateFormat = "yyyyMMdd-HHmm"
		return formatter.string(from: Date())
	}
}
