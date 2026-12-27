//
//  AppUpdateChecker.swift
//  RyukSign
//

import Foundation
import Combine
import CoreData
import AltSourceKit
import OSLog

struct AppUpdate: Identifiable, Sendable {
	struct Candidate: Identifiable, Hashable, Sendable {
		let sourceID: String
		let sourceName: String
		let repository: ASRepository
		let app: ASRepository.App

		var id: String { sourceID + "/" + app.currentUniqueId }
		var version: String { app.currentVersion ?? "" }

		static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
		func hash(into hasher: inout Hasher) { hasher.combine(id) }

		func matches(_ pin: AppOrigin) -> Bool {
			sourceID == pin.source && app.name == pin.name
		}
	}

	let id: String
	let name: String
	let installedVersion: String
	let libraryUUID: String
	let libraryUUIDs: [String]
	let candidates: [Candidate]
	let isPinned: Bool

	var best: Candidate { candidates[0] }

	func scoped(to sourceIDs: Set<String>) -> AppUpdate? {
		let scoped = candidates.filter { sourceIDs.contains($0.sourceID) }
		guard !scoped.isEmpty else { return nil }
		return AppUpdate(
			id: id,
			name: name,
			installedVersion: installedVersion,
			libraryUUID: libraryUUID,
			libraryUUIDs: libraryUUIDs,
			candidates: scoped,
			isPinned: isPinned && scoped[0].id == best.id
		)
	}
}

@MainActor
final class AppUpdateChecker: ObservableObject {
	static let shared = AppUpdateChecker()
	static let newestKey = "RyukSign.updateToNewest"
	static let singleSourceKey = "RyukSign.updateSingleSourceDirectly"
	static let launchCheckKey = "RyukSign.checkUpdatesOnLaunch"
	static let groupKey = "RyukSign.groupUpdatesByApp"
	static let updateAllKey = "RyukSign.showsUpdateAll"

	@Published private(set) var updates: [AppUpdate] = []
	@Published private(set) var lastCheckFailed = false
	@Published private(set) var pins: [String: AppOrigin]

	private(set) var libraryKeys: Set<String> = []
	private var _byLibraryUUID: [String: AppUpdate] = [:]
	private var _githubByUUID: [String: GitHubDownload] = [:]
	private var _githubKeys: [String: String] = [:]
	private var _didPrune = false
	private var _task: Task<Void, Never>?
	private var _cancellables = Set<AnyCancellable>()
	private let _trigger = PassthroughSubject<Void, Never>()

	var updateCount: Int { Set(updates.map(\.id)).union(_githubKeys.values).count }

	private init() {
		pins = (try? Self.persistedPins()) ?? [:]

		let library = NotificationCenter.default
			.publisher(for: .NSManagedObjectContextObjectsDidChange, object: Storage.shared.context)
			.filter(Self._touchesLibrary)
			.map { _ in }

		Publishers.MergeMany(
			SourcesViewModel.shared.$sources.handleEvents(receiveOutput: { [weak self] sources in
				guard let self else { return }
				_task?.cancel()
				let ids = Set(sources.keys.compactMap(\.identifier))
				let current = updates.filter { $0.candidates.allSatisfy { ids.contains($0.sourceID) } }
				if current.count != updates.count {
					let valid = Set(current.map(\.id))
					_byLibraryUUID = _byLibraryUUID.filter { valid.contains($0.value.id) }
					updates = current
				}
			}).map { _ in }.eraseToAnyPublisher(),
			Storage.shared.$isReady.map { _ in }.eraseToAnyPublisher(),
			library.eraseToAnyPublisher(),
			NotificationCenter.default.publisher(for: .skippedUpdatesChanged).map { _ in }.eraseToAnyPublisher(),
			NotificationCenter.default.publisher(for: AppOrigins.didChange).map { _ in }.eraseToAnyPublisher(),
			_trigger.eraseToAnyPublisher()
		)
		.debounce(for: .milliseconds(300), scheduler: RunLoop.main)
		.sink { [weak self] in self?._recompute() }
		.store(in: &_cancellables)

		GitHubSources.shared.$releases.dropFirst().sink { [weak self] inventories in
			guard let self else { return }
			_task?.cancel()
			_githubByUUID = _githubByUUID.filter { _, item in
				inventories[item.repository]?.contains { $0.snapshotID == item.release.snapshotID } == true
			}
			_githubKeys = _githubKeys.filter { self._githubByUUID[$0.key] != nil }
			objectWillChange.send()
			_trigger.send()
		}.store(in: &_cancellables)

		NotificationCenter.default.publisher(for: RepositoryProvider.didChange)
			.sink { [weak self] _ in
				guard let self else { return }
				_task?.cancel()
				_byLibraryUUID.removeAll()
				_githubByUUID.removeAll()
				_githubKeys.removeAll()
				updates = []
				_trigger.send()
			}
			.store(in: &_cancellables)
	}

	// MARK: Queries
	static func persistedPins() throws -> [String:AppOrigin] {
		guard let value = UserDefaults.standard.object(forKey:SourcePreferenceKey.updatePins.rawValue) else { return [:] }
		guard let bytes = value as? Data else { throw CocoaError(.fileReadCorruptFile) }
		return try JSONDecoder().decode([String:AppOrigin].self,from:bytes)
	}
	func reloadPreferences() {
		pins = (try? Self.persistedPins()) ?? [:]
		SkippedUpdatesManager.shared.reloadPreferences()
		_task?.cancel()
		_byLibraryUUID.removeAll(); _githubByUUID.removeAll(); _githubKeys.removeAll()
		libraryKeys.removeAll(); updates.removeAll()
		_trigger.send()
	}

	func update(for app: AppInfoPresentable) -> AppUpdate? {
		app.uuid.flatMap { _byLibraryUUID[$0] }
	}

	func gitHubUpdate(for app: AppInfoPresentable) -> GitHubDownload? {
		guard let item = app.uuid.flatMap({ _githubByUUID[$0] }), GitHubSources.shared.contains(item) else { return nil }
		return item
	}

	func updates(in sourceIDs: Set<String>) -> [AppUpdate] {
		updates.compactMap { $0.scoped(to: sourceIDs) }
	}

	func libraryApp(for update: AppUpdate) -> AppInfoPresentable? {
		Storage.shared.app(withUuid: update.libraryUUID)
	}

	func origin(for app: ASRepository.App, version: String? = nil) -> AppOrigin? {
		// Open routes retain this listing even after its catalog is replaced.
		guard let source = app.sourceIdentifier else { return nil }
		return AppOrigin(source: source, appID: app.id, name: app.name, version: version ?? app.currentVersion)
	}

	// MARK: Actions

	func isAutomatic(_ update: AppUpdate) -> Bool {
		let defaults = UserDefaults.standard
		return update.isPinned
			|| defaults.bool(forKey: Self.newestKey)
			|| (update.candidates.count == 1 && defaults.object(forKey: Self.singleSourceKey) as? Bool ?? true)
	}

	/// False: caller should show the picker.
	@discardableResult
	func autoUpdate(_ update: AppUpdate) -> Bool {
		isAutomatic(update) && startUpdate(update.best)
	}

	func isCurrent(_ candidate: AppUpdate.Candidate) -> Bool {
		guard candidate.sourceID == candidate.app.sourceIdentifier, let url = candidate.app.currentDownloadUrl else { return false }
		return SourcesViewModel.shared.hasLiveListing(for: candidate.app, downloadURL: url)
	}

	@discardableResult
	func startUpdate(_ candidate: AppUpdate.Candidate, then action: AutoSignManager.Action? = nil) -> Bool {
		guard isCurrent(candidate) else { return false }
		return DownloadManager.shared.startDownload(for: candidate.app, then: action) != nil
	}

	func pin(_ candidate: AppUpdate.Candidate?, for key: String) {
		pins[key] = candidate.map {
			AppOrigin(source: $0.sourceID, appID: $0.app.id, name: $0.app.name, version: nil)
		}
		UserDefaults.standard.set(try? JSONEncoder().encode(pins), forKey: SourcePreferenceKey.updatePins.rawValue)
		NotificationCenter.default.post(name:.init("RyukSign.updatePinsChanged"),object:nil)
		_trigger.send()
	}

	func isPinned(_ candidate: AppUpdate.Candidate, for key: String) -> Bool {
		pins[key].map(candidate.matches) ?? false
	}

	// MARK: Compute

	func recompute() async {
		_recompute()
		await _task?.value
	}

	private func _recompute() {
		let sources = SourcesViewModel.shared.sources.compactMap { source, repo in
			source.identifier.map { SourceSnapshot(id: $0, name: source.name ?? repo.name ?? "", repository: repo) }
		}
		let origins = AppOrigins.shared.all
		let storage = Storage.shared
		let apps: [AppInfoPresentable]
		do {
			try storage.requireReady()
			// getAllApps suppresses individual fetch failures; pruning needs a complete snapshot.
			let signed = try storage.context.fetch(Signed.fetchRequest())
			let imported = try storage.context.fetch(Imported.fetchRequest())
			apps = signed.map { $0 as AppInfoPresentable } + imported.map { $0 as AppInfoPresentable }
		} catch {
			_task?.cancel()
			lastCheckFailed = true
			Logger.misc.error("Update check could not read the library: \(error.localizedDescription)")
			return
		}
		let library = apps.compactMap { LibraryEntry($0, origins: origins) }

		if !_didPrune, !storage.context.hasChanges {
			_didPrune = true
			// Missing version/identifier excludes an app from updates, not from origin retention.
			let uuids = Set(apps.compactMap(\.uuid))
			AppOrigins.shared.prune(keeping: uuids)
			AppOffload.shared.prune(keeping: uuids)
		}

		let input = Input(
			sources: sources,
			library: library,
			ignored: SkippedUpdatesManager.shared.bundleIDs,
			pins: pins
		)

		let inventories = Dictionary(uniqueKeysWithValues: GitHubSources.shared.releases.map { ($0.key.source, ($0.key, $0.value)) })
		let revision = GitHubSources.shared.revision
		var gitHubUpdates: [String: GitHubDownload] = [:]
		var gitHubKeys: [String: String] = [:]
		for (key, copies) in Dictionary(grouping: library, by: \.key) where !input.ignored.contains(key) {
			guard let latest = copies.max(by: { Self.isNewerGitHubVersion($1.installedVersion, than: $0.installedVersion) }) else { continue }
			for copy in copies {
				guard let origin = copy.origin, let source = origin.source, let (repo, releases) = inventories[source],
					  let update = GitHubDownload.update(for: origin, in: repo, releases: releases, newer: Self.isNewerGitHubVersion),
					  Self.isNewerGitHubVersion(update.release.tag_name, than: latest.installedVersion) else { continue }
				gitHubUpdates[copy.uuid] = update
				gitHubKeys[copy.uuid] = key
				break
			}
		}

		_task?.cancel()
		_task = Task {
			let result = await Task.detached(priority: .utility) { Self._compute(input) }.value
			guard !Task.isCancelled, revision == GitHubSources.shared.revision else { return }

			libraryKeys = result.libraryKeys
			_githubByUUID = gitHubUpdates
			_githubKeys = gitHubKeys
			_byLibraryUUID = result.updates.reduce(into: [:]) { map, update in
				for uuid in update.libraryUUIDs { map[uuid] = update }
			}
			updates = result.updates
			lastCheckFailed = false
		}
	}

	private static func _touchesLibrary(_ note: Notification) -> Bool {
		[NSInsertedObjectsKey, NSDeletedObjectsKey, NSUpdatedObjectsKey].contains { key in
			(note.userInfo?[key] as? Set<NSManagedObject>)?.contains { $0 is Signed || $0 is Imported } == true
		}
	}

	struct SourceSnapshot: Sendable {
		let id: String
		let name: String
		let repository: ASRepository
	}

	struct LibraryEntry: Sendable {
		let uuid: String
		let key: String
		let name: String
		let version: String
		let origin: AppOrigin?

		// Tweaked builds misreport their bundle version.
		var installedVersion: String { origin?.version ?? version }

		init?(_ app: AppInfoPresentable, origins: [String: AppOrigin]) {
			guard
				let uuid = app.uuid,
				let key = app.originalIdentifier ?? app.identifier, !key.isEmpty,
				let version = app.version
			else {
				return nil
			}
			self.uuid = uuid
			self.key = key
			self.name = app.name ?? key
			self.version = version
			self.origin = origins[uuid]
		}
	}

	struct Input: Sendable {
		let sources: [SourceSnapshot]
		let library: [LibraryEntry]
		let ignored: Set<String>
		let pins: [String: AppOrigin]
	}

	struct Output: Sendable {
		let updates: [AppUpdate]
		let libraryKeys: Set<String>
	}

	private struct Group {
		let key: String
		let entries: [LibraryEntry]
		let top: LibraryEntry
		var candidates: [AppUpdate.Candidate] = []
	}

	nonisolated static func _compute(_ input: Input) -> Output {
		var groups: [String: Group] = Dictionary(grouping: input.library, by: \.key).mapValues { entries in
			let top = entries.max { isNewerVersion($1.installedVersion, than: $0.installedVersion) }!
			return Group(key: top.key, entries: entries, top: top)
		}

		var keysByAppID: [String: [String]] = [:]
		for group in groups.values {
			for id in Set([group.key] + group.entries.compactMap(\.origin?.appID)) {
				keysByAppID[id, default: []].append(group.key)
			}
		}

		for source in input.sources {
			for app in source.repository.apps {
				guard let keys = app.id.flatMap({ keysByAppID[$0] }) else { continue }

				let candidate = AppUpdate.Candidate(sourceID: source.id, sourceName: source.name, repository: source.repository, app: app)
				for key in keys { groups[key]?.candidates.append(candidate) }
			}
		}

		let updates = groups.values.compactMap { group -> AppUpdate? in
			let ignored = input.ignored.contains(group.key) || group.entries.contains { $0.origin?.appID.map(input.ignored.contains) == true }
			guard !ignored else { return nil }

			var seen: Set<String> = []
			var candidates = group.candidates
				.filter { isNewerVersion($0.version, than: group.top.installedVersion) && seen.insert($0.id).inserted }
				.sorted(by: _isPreferred)

			let pin = input.pins[group.key]
			let pinnedExists = pin.map { pin in group.candidates.contains { $0.matches(pin) } } ?? false
			if let pin, pinnedExists {
				guard let index = candidates.firstIndex(where: { $0.matches(pin) }) else { return nil }
				candidates.insert(candidates.remove(at: index), at: 0)
			}

			guard !candidates.isEmpty else { return nil }

			return AppUpdate(
				id: group.key,
				name: group.top.name,
				installedVersion: group.top.installedVersion,
				libraryUUID: group.top.uuid,
				libraryUUIDs: group.entries.map(\.uuid),
				candidates: candidates,
				isPinned: pinnedExists
			)
		}
		.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

		return Output(updates: updates, libraryKeys: Set(groups.keys))
	}

	nonisolated private static func _isPreferred(_ lhs: AppUpdate.Candidate, _ rhs: AppUpdate.Candidate) -> Bool {
		if isNewerVersion(lhs.version, than: rhs.version) { return true }
		if isNewerVersion(rhs.version, than: lhs.version) { return false }
		return (lhs.app.currentDate?.date ?? .distantPast) > (rhs.app.currentDate?.date ?? .distantPast)
	}

	// MARK: Versions

	nonisolated static func isNewerGitHubVersion(_ new: String, than old: String) -> Bool {
		if isNewerVersion(new, than: old) { return true }
		if isNewerVersion(old, than: new) { return false }
		func prerelease(_ version: String) -> [Substring] {
			let tag = version.prefix { $0 != "+" }
			guard let dash = tag.firstIndex(of: "-") else { return [] }
			return tag[tag.index(after: dash)...].split(separator: ".")
		}
		let lhs = prerelease(new), rhs = prerelease(old)
		if lhs.isEmpty || rhs.isEmpty { return lhs.isEmpty && !rhs.isEmpty }
		for (a, b) in zip(lhs, rhs) where a != b {
			switch (Int(a), Int(b)) {
			case let (x?, y?): return x > y
			case (nil, _?): return true
			case (_?, nil): return false
			case (nil, nil): return a > b
			}
		}
		return lhs.count > rhs.count
	}

	// "1.2 (tweak 3.0)" reads as 1.2.
	nonisolated static func isNewerVersion(_ new: String, than old: String) -> Bool {
		let lhs = _components(new)
		let rhs = _components(old)

		for i in 0..<max(lhs.count, rhs.count) {
			let a = i < lhs.count ? lhs[i] : 0
			let b = i < rhs.count ? rhs[i] : 0
			if a != b { return a > b }
		}
		return false
	}

	nonisolated private static func _components(_ version: String) -> [Int] {
		version
			.drop { !($0.isASCII && $0.isNumber) }
			.prefix { ($0.isASCII && $0.isNumber) || $0 == "." }
			.split(separator: ".")
			.compactMap { Int($0) }
	}
}
