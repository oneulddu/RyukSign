import Foundation
import Combine

@MainActor final class GitHubSources: ObservableObject {
	static let shared = GitHubSources()
	private let key = SourcePreferenceKey.gitHubRepositories.rawValue
	@Published private(set) var repositories: [GitHubRepository]
	private(set) var revision = UUID()
	@Published private(set) var releases: [GitHubRepository: [GitHubRelease]] = [:] {
		willSet { revision = UUID() }
	}
	@Published private(set) var errors: [GitHubRepository: String] = [:]
	private var loads: [GitHubRepository: UUID] = [:]
	private var privateInventories = Set<GitHubRepository>()
	private var lastAttempt: [GitHubRepository: Date] = [:]
	private static let refreshInterval: TimeInterval = 5 * 60
	private var observer: AnyCancellable?

	private init() {
		repositories = (UserDefaults.standard.stringArray(forKey: key) ?? []).compactMap { try? GitHubRepository($0) }
		observer = NotificationCenter.default.publisher(for: RepositoryProvider.didChange).sink { [weak self] note in
			guard note.object as? RepositoryProvider == .github, let self else { return }
			loads.removeAll()
			privateInventories.removeAll()
			lastAttempt.removeAll()
			releases.removeAll()
			errors.removeAll()
			Task { await self.refreshStale() }
		}
	}

	func add(_ repository: GitHubRepository) throws {
		guard !repositories.contains(repository) else { throw RepositoryError.alreadyAdded }
		repositories.append(repository)
		UserDefaults.standard.set(repositories.map(\.id), forKey: key)
	}

	func remove(_ repository: GitHubRepository) {
		loads[repository] = nil
		privateInventories.remove(repository)
		lastAttempt[repository] = nil
		releases[repository] = nil
		errors[repository] = nil
		repositories.removeAll { $0 == repository }
		UserDefaults.standard.set(repositories.map(\.id), forKey: key)
	}

	func refreshStale() async {
		for repository in repositories where Date().timeIntervalSince(lastAttempt[repository] ?? .distantPast) >= Self.refreshInterval {
			await load(repository)
		}
	}

	func load(_ repository: GitHubRepository) async {
		guard repositories.contains(repository) else { return }
		let load = UUID()
		loads[repository] = load
		lastAttempt[repository] = Date()
		errors[repository] = nil
		do {
			let result = try await GitHubClient.releases(repository) { @MainActor denial in
				guard self.loads[repository] == load, denial.revokes(privateSnapshot: self.privateInventories.contains(repository)) else { return }
				self.privateInventories.remove(repository)
				self.releases.removeValue(forKey: repository)
			}
			guard loads[repository] == load else { return }
			if result.authenticated { privateInventories.insert(repository) } else { privateInventories.remove(repository) }
			releases[repository] = result.items
		} catch {
			guard loads[repository] == load else { return }
			errors[repository] = (error as? RepositoryRequests.Failure)?.errorDescription ?? "Could not load releases. Check your connection and repository access."
		}
	}

	func contains(_ item: GitHubDownload) -> Bool {
		releases[item.repository]?.contains { $0.snapshotID == item.release.snapshotID && $0.assets.contains { $0.id == item.asset.id } } == true
	}
}
