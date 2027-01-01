//
//  SourcesViewModel.swift
//  RyukSign
//
//  Created by samara on 30.04.2025.
//

import Foundation
import Combine
import AltSourceKit
import SwiftUI
import NimbleJSON
import OSLog

// MARK: - Class
enum SourceObservation {
	case verifiedPublic(ASRepository, [URL])
	case deniedOrAuthenticated
}

final class SourcesViewModel: ObservableObject {
	static let shared = SourcesViewModel()

	typealias RepositoryDataHandler = Result<ASRepository, Error>

	/// `true` when no load is in progress (idle).
	@Published var isFinished = true
	@Published var sources: [AltSource: ASRepository] = [:]
	/// Sources whose latest fetch failed; their entry in `sources`, if any, is a stale snapshot.
	@MainActor private(set) var failedSources: Set<AltSource> = []

	/// The single in-flight load. All loads are serialized through this.
	private var currentFetchTask: Task<Bool, Never>?
	typealias Settled = @MainActor ([AltSource: SourceObservation]) async -> Bool
	typealias Check = (deny: @MainActor (AltSource) -> Void, classificationFailed: @MainActor () -> Void, settle: Settled)
	var beginCheck: (@MainActor () -> Check)?
	private var activeKey: Set<String>?
	private var activeForced = false
	private var publicRevision: UInt64 = 0
	private var sequence: UInt64 = 0
	private var evidence: [AltSource: (sequence: UInt64, observation: SourceObservation)] = [:]
	/// Source URLs of the last completed load; skips re-fetching an identical set.
	private var lastLoadedKey: Set<String>?
	private var backgroundTaskManager: BackgroundTaskManager?
	// Context of successfully loaded premium data; credentials never leave memory.
	private var privateContexts: [AltSource: RepositoryAttempt.Access] = [:]
	private var privateCatalogs = Set<AltSource>()
	private var premiumObserver: AnyCancellable?
	private var repositoryObserver: AnyCancellable?

	func sourceID(for repository: ASRepository) -> String? {
		repository.apps.first?.sourceIdentifier
	}

	@MainActor func reload(_ changed: [AltSource]) async {
		await fetchSources(Storage.shared.getSources(), refresh: true)
	}

	@MainActor static func sourceRequests(_ url: URL) throws -> RepositoryRequests {
		try RepositoryProvider.validateSource(url)
		shared.observeAuthentication()
		if let kind = PremiumAuthority.normal(url) {
			let headers = RyukSignAPI.authHeaders(for: url)
			return try RepositoryRequests(primary: RepositoryAttempt(RyukSignAPI.catalogURL(for: url), access: .premium(headers["ryukSignUUID"], kind), headers: headers, cacheable: false))
		}
		if let source = GitHubSource(url) { return try source.requests() }
		return try RepositoryProvider.requests(for: url)
	}

	static func listing(_ listing: ASRepository.App, matches app: ASRepository.App, at url: URL) -> Bool {
		let sameApp = app.id.map { listing.id == $0 } ?? (listing.uuid == app.uuid)
		return sameApp && (listing.currentDownloadUrl == url || listing.versions?.contains { $0.downloadURL == url } == true)
	}

	@MainActor func hasLiveListing(for app: ASRepository.App, downloadURL: URL) -> Bool {
		requiresFreshDownload(for: app, downloadURL: downloadURL) != nil
	}

	@MainActor func anonymousCatalog(for app: ASRepository.App) -> (AltSource, ASRepository, [URL])? {
		guard let id = app.sourceIdentifier else { return nil }
		for (row, repo) in sources where row.identifier == id {
			if case let .verifiedPublic(current, path) = Self.shared.evidence[row]?.observation, path.first == row.sourceURL,
			   hasCurrentAuthentication(row), repo.apps.contains(where: { $0.uuid == app.uuid }),
			   current.apps.contains(where: { $0.uuid == app.uuid || ($0.id != nil && $0.id == app.id && $0.name == app.name) }) {
				return (row, current, path)
			}
		}
		return nil
	}

	@MainActor func verifiedListing(where matches: (AltSource) -> Bool) -> (AltSource, ASRepository, [URL])? {
		for (row, value) in Self.shared.evidence where matches(row) {
			if case let .verifiedPublic(repo,path) = value.observation { return (row,repo,path) }
		}
		return nil
	}

	@MainActor var anonymousEndpoints: Set<URL> {
		Set(evidence.compactMap { row, item in
			guard case let .verifiedPublic(_, hops) = item.observation, row.sourceURL == hops.first else { return nil }
			return row.sourceURL
		})
	}

	/// Nil means the requested asset no longer belongs to this source.
	@MainActor func requiresFreshDownload(for app: ASRepository.App, downloadURL: URL) -> Bool? {
		guard let sourceID = app.sourceIdentifier, let source = sources.first(where: { source, repo in
			source.identifier == sourceID && repo.apps.contains { Self.listing($0, matches: app, at: downloadURL) }
		})?.key else { return nil }
		return privateCatalogs.contains(source)
	}

	@MainActor
	private func repository(_ repository: ASRepository, attributedTo source: AltSource) -> ASRepository {
		var repository = repository
		for index in repository.apps.indices {
			repository.apps[index].sourceIdentifier = source.identifier
		}
		return repository
	}

	@MainActor
	private func hasCurrentAuthentication(_ source: AltSource) -> Bool {
		guard let url = source.sourceURL, let requests = try? Self.sourceRequests(url) else { return false }
		return (privateContexts[source] ?? .anonymous) == requests.primary.access
	}

	@MainActor
	private func publish(_ working: inout [AltSource: ASRepository]) {
		// Authentication can change during any cache/network await, including another batch.
		working = working.filter { hasCurrentAuthentication($0.key) }
		privateContexts = privateContexts.filter { working[$0.key] != nil }
		privateCatalogs.formIntersection(working.keys)
		failedSources = failedSources.filter { $0.sourceURL != nil }
		sources = working
	}

	private func key(for sources: [AltSource]) -> Set<String> {
		Set(sources.compactMap { $0.sourceURL?.absoluteString })
	}

	@MainActor
	func refreshGitHubIcons() {
		sources = sources.mapValues(GitHubAppInfo.applyIcons)
	}

	@MainActor
	func olderVersions(for app: ASRepository.App, page: Int) async throws -> (versions: [ASRepository.App.Version], hasMore: Bool) {
		guard let id = app.id, let sourceID = app.sourceIdentifier,
			  let (row, repository) = sources.first(where: { $0.key.identifier == sourceID && $0.value.apps.contains { $0.uuid == app.uuid } }),
			  let url = row.sourceURL, let source = GitHubSource(repository), source.id == GitHubSource(url)?.id,
			  !RyukSignAPI.isPremiumSource(url) else { throw RepositoryError.invalidURL }
		var requests = try source.requests(page: page)
		if let agent = UserAgentSettings.value(forSource: sourceID) { requests.setUserAgent(agent) }
		let result = try await source.versions(of: id, page: page, requests: requests)
		try Task.checkCancellation()
		guard row.sourceURL == url, isCurrent(requests.context, for: url),
			  let index = sources[row]?.apps.firstIndex(where: { $0.uuid == app.uuid }) else { throw CancellationError() }
		if requests.primary.isAuthenticated { privateCatalogs.insert(row) }
		let known = Set(sources[row]?.apps[index].versions?.compactMap(\.downloadURL) ?? [])
		let new = result.versions.filter { version in version.downloadURL.map { !known.contains($0) } == true }
		if !new.isEmpty { sources[row]?.apps[index].versions?.append(contentsOf: new) }
		return (new, result.hasMore)
	}

	@MainActor
	func refreshStale(_ sources: [AltSource]) async {
		if currentFetchTask == nil {
			lastLoadedKey = nil
		}
		await fetchSources(sources)
	}

	/// Loads every source's repository. Concurrent calls are serialized and coalesced.
	@MainActor
	func fetchSources(_ sources: FetchedResults<AltSource>, refresh: Bool = false, batchSize: Int = 4) async {
		await fetchSources(Array(sources), refresh: refresh, batchSize: batchSize)
	}

	@MainActor
	private func observeAuthentication() {
		if premiumObserver == nil {
			premiumObserver = NotificationCenter.default.publisher(for: PremiumAuthority.didChange).sink { [weak self] _ in
				guard let self else { return }
				self.sources = self.sources.filter { source, _ in
					if case .premium = self.privateContexts[source] { return false }
					return true
				}
				self.privateContexts = self.privateContexts.filter { self.sources[$0.key] != nil }
				self.invalidateFetchKey()
			}
		}
		if repositoryObserver == nil {
			repositoryObserver = NotificationCenter.default.publisher(for: RepositoryProvider.didChange).sink { [weak self] _ in
				guard let self else { return }
				self.invalidateFetchKey()
				var current = self.sources
				self.publish(&current)
				Task { await self.fetchSources(Storage.shared.getSources(), refresh: true) }
			}
		}
	}

	@MainActor func fetchSources(_ sourcesArray: [AltSource], refresh: Bool = false, batchSize: Int = 4) async {
		observeAuthentication()
		var visible = sources
		publish(&visible)
		let newKey = key(for: sourcesArray)

		// Coalesce: wait out any in-flight load. The task self-clears in its own
		// defer so awaiters exit instead of busy-spinning the main actor (0x8BADF00D).
		while let running = currentFetchTask {
			let equivalent = activeKey == newKey && (!refresh || activeForced)
			_ = await running.value
			if equivalent, sourcesArray.allSatisfy(hasCurrentAuthentication) { return }
		}

		// Same source set already loaded — skip (pull-to-refresh bypasses this).
		if !refresh, newKey == lastLoadedKey, sourcesArray.allSatisfy(hasCurrentAuthentication) {
			return
		}

		let task = Task {
			defer { self.currentFetchTask = nil; self.activeKey = nil }
			return await self._performFetch(sourcesArray, key: newKey, force: refresh, batchSize: batchSize)
		}
		currentFetchTask = task
		activeKey = newKey
		activeForced = refresh
		_ = await task.value
	}

	@MainActor
	private func _performFetch(_ sourcesArray: [AltSource], key: Set<String>, force: Bool, batchSize: Int, backgroundRefresh: Bool = false) async -> Bool {
		isFinished = false
		let check = beginCheck?()
		let owner = Self.shared
		let revision = owner.publicRevision
		owner.sequence += 1
		let sequence = owner.sequence
		var observations = [AltSource: SourceObservation]()

		if !backgroundRefresh, backgroundTaskManager == nil {
			backgroundTaskManager = BackgroundTaskManager(
				taskName: "SourcesViewModel",
				expirationTitle: "Loading repositories",
				expirationBody: "Repository loading will continue when you reopen the app"
			)
			backgroundTaskManager?.start()
		}

		defer {
			lastLoadedKey = key
			isFinished = true
			backgroundTaskManager?.stop()
			backgroundTaskManager = nil
		}

		// Read CoreData (AltSource) fields on the main actor — it's not thread-safe.
		struct FetchItem {
			let source: AltSource
			let endpoint: URL
			let requests: RepositoryRequests
			var url: URL { GitHubSource(endpoint) == nil ? requests.primary.request.url! : endpoint }
			var canUseCache: Bool { requests.primary.isCacheable }
			var cachedAt: Date?
		}

		var items: [FetchItem] = sourcesArray.compactMap { source in
			guard let url = source.sourceURL else {
				Logger.misc.error("Source has no URL: \(source.name ?? "Unknown", privacy: .public)")
				return nil
			}
			guard var requests = try? Self.sourceRequests(url) else { return nil }
			if let agent = UserAgentSettings.value(forSource: source.identifier) { requests.setUserAgent(agent) }
			return FetchItem(source: source, endpoint: url, requests: requests)
		}

		Logger.misc.info("fetchSources START: \(items.count, privacy: .public) sources")

		// Publish into a working copy cumulatively so `sources` is never blanked mid-load.
		var working: [AltSource: ASRepository] = [:]
		let cacheEnabled = !backgroundRefresh && SourceCache.isEnabled
		for item in items {
			working[item.source] = sources[item.source]
		}
		publish(&working)

		if cacheEnabled {
			// Small sources shouldn't wait on huge catalogs.
			await withTaskGroup(of: (index: Int, date: Date, repo: ASRepository)?.self) { group in
				for (index, item) in items.enumerated() where item.canUseCache {
					let url = item.url
					group.addTask(priority: .userInitiated) {
						guard let hit = SourceCache.data(for: url),
							let repo = try? JSONDecoder().decode(ASRepository.self, from: hit.data)
						else { return nil }
						return (index, hit.date, GitHubAppInfo.applyIcons(to: repo))
					}
				}
				for await hit in group {
					guard let hit else { continue }
					let source = items[hit.index].source
					items[hit.index].cachedAt = hit.date
					working = sources
					if working[source] == nil {
						working[source] = repository(hit.repo, attributedTo: source)
						publish(&working)
					}
				}
			}
		}

		if cacheEnabled {
			items = items.filter { item in
				!item.canUseCache || force || item.cachedAt.map(SourceCache.isStale) ?? true
			}
		}

		for startIndex in stride(from: 0, to: items.count, by: batchSize) {
			guard !Task.isCancelled else { return false }
			let endIndex = min(startIndex + batchSize, items.count)
			let batch = Array(items[startIndex..<endIndex])

			// Child tasks touch only Sendable values, never the NSManagedObject.
			await withTaskGroup(of: (Int, ASRepository?, RepositoryAttempt?, [URL]?, RepositoryRequests.Failure?).self) { group in
				for (offset, item) in batch.enumerated() {
					let globalIndex = startIndex + offset
					let url = item.url
					let requests = item.requests
					let endpoint = item.endpoint
					let cacheURL = cacheEnabled && item.canUseCache ? url : nil

					let deny: @MainActor (RepositoryRequests.Rejection) -> Void = { denial in
						guard let original = item.source.sourceURL, self.isCurrent(requests.context, for: original),
							  denial.revokes(privateSnapshot: self.privateCatalogs.contains(item.source)) else { return }
						self.sources.removeValue(forKey: item.source)
						self.privateContexts.removeValue(forKey: item.source)
						self.privateCatalogs.remove(item.source)
					}
					group.addTask {
						do {
							let result = try await requests.fetchCatalog(from: endpoint, onDenial: deny, onData: { data in
								if let cacheURL { SourceCache.store(data, for: cacheURL) }
							})
							return (globalIndex, GitHubAppInfo.applyIcons(to: result.value), result.attempt, result.anonymousPath, nil)
						} catch {
							Logger.misc.error("Source fetch failed for \(url.host ?? "", privacy: .public)")
							return (globalIndex, nil, nil, nil, error as? RepositoryRequests.Failure)
						}
					}
				}

				for await (idx, repo, attempt, hops, failure) in group {
					working = sources
					let item = items[idx]
					guard let url = item.source.sourceURL, url == item.endpoint, isCurrent(item.requests.context, for: url) else {
						working.removeValue(forKey: item.source)
						privateContexts.removeValue(forKey: item.source)
						failedSources.remove(item.source)
						publish(&working)
						continue
					}
					if repo == nil { failedSources.insert(item.source) } else { failedSources.remove(item.source) }
					let outcome: SourceObservation
					if let repo, let attempt {
						let listing = repository(repo, attributedTo: item.source)
						privateContexts[item.source] = item.requests.primary.access
						if attempt.isAuthenticated { privateCatalogs.insert(item.source) } else { privateCatalogs.remove(item.source) }
						working[item.source] = listing
						if attempt.authoritative, let hops {
							guard !Task.isCancelled else { continue }
							guard let policy = try? PublicCatalog.committed() else {
								if revision == owner.publicRevision {
									owner.invalidateFetchKey()
									check?.classificationFailed()
								}
								publish(&working)
								continue
							}
							let path = [url] + hops
							outcome = policy.verifies(item.source, repository: repo, path: path) ? .verifiedPublic(listing, path) : .deniedOrAuthenticated
						} else { outcome = .deniedOrAuthenticated }
					} else if let failure {
						do {
							guard let observation = try Self.failedObservation(failure, configured: url) else { continue }
							outcome = observation
						} catch {
							if revision == owner.publicRevision { owner.invalidateFetchKey(); check?.classificationFailed() }
							continue
						}
					} else { continue }
					if revision == owner.publicRevision, sequence >= (owner.evidence[item.source]?.sequence ?? 0) {
						owner.evidence[item.source] = (sequence, outcome)
						observations[item.source] = outcome
						if case .deniedOrAuthenticated = outcome { check?.deny(item.source) }
					}
					publish(&working)
				}
			}
		}

		Logger.misc.info("fetchSources DONE: \(working.count, privacy: .public)/\(items.count, privacy: .public) loaded")
		guard !Task.isCancelled, !items.isEmpty || sourcesArray.isEmpty else { return false }
		return await check?.settle(observations.filter { owner.evidence[$0.key]?.sequence == sequence }) ?? false
	}

	@MainActor static func failedObservation(_ failure: RepositoryRequests.Failure, configured: URL) throws -> SourceObservation? {
		guard !failure.deniesPublication, let hops = failure.observedPath else { return .deniedOrAuthenticated }
		return try PublicCatalog.committed().publicPath([configured] + hops) ? nil : .deniedOrAuthenticated
	}

	@MainActor func backgroundCheck(_ rows: [AltSource], begin: @escaping @MainActor () -> Check) async -> Bool {
		let endpoints = key(for: rows)
		if activeForced, let activeKey, endpoints.isSubset(of: activeKey), let running = currentFetchTask {
			return await running.value
		}
		let worker = SourcesViewModel()
		worker.beginCheck = begin
		return await worker._performFetch(rows, key: endpoints, force: true, batchSize: 4, backgroundRefresh: true)
	}

	@MainActor func invalidateFetchKey(clearProvenance: Bool = true) {
		if clearProvenance {
			Self.shared.publicRevision += 1
			Self.shared.evidence.removeAll()
		}
		activeKey = nil
		lastLoadedKey = nil
	}

	@MainActor func isCurrent(_ context: RepositoryRequests.Context, for url: URL) -> Bool {
		(try? Self.sourceRequests(url).context) == context
	}
}

struct CatalogFetch {
	let url: URL
	let data: ASRepository
	let context: RepositoryRequests.Context
	@MainActor var isCurrent: Bool { SourcesViewModel.shared.isCurrent(context, for: url) }
}
