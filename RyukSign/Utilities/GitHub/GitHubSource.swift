//
//  GitHubSource.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import AltSourceKit
import NimbleJSON

struct GitHubSource: Equatable {
	final class ImportedApp {
		let identifier: String?
		let uuid: String?

		init(identifier: String?, uuid: String?) {
			self.identifier = identifier
			self.uuid = uuid
		}
	}
	static let sessionApps = NSCache<NSString, ImportedApp>()

	let owner: String
	let repo: String
	var prereleases: Bool
	/// What GitHub Actions built from the default branch, only downloads with a token
	var nightlies: Bool

	private static let _allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")

	init?(_ url: URL) {
		guard
			["http", "https"].contains(url.scheme?.lowercased()),
			["github.com", "www.github.com"].contains(url.host?.lowercased()),
			url.port == nil || url.port == (url.scheme?.lowercased() == "https" ? 443 : 80),
			!SourceURLPolicy.unsafe(url), let path = try? RepositoryPath.segments(url)
		else { return nil }

		// Files inside a repository or release are regular sources
		guard path.count >= 2, path.count == 2 || path[2] == "tree" || (path[2] == "releases" && !path.contains("download")) else { return nil }

		let repo = path[1].hasSuffix(".git") ? String(path[1].dropLast(4)) : path[1]
		guard [path[0], repo].allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.rangeOfCharacter(from: Self._allowed.inverted) == nil }) else { return nil }

		self.owner = path[0]
		self.repo = repo
		let options = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? []
		self.prereleases = options.contains("prereleases")
		self.nightlies = options.contains("nightlies")
	}

	init?(text: String) {
		let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
		let address = (try? GitHubRepository(text))?.source ?? (text.contains("://") ? text : "https://" + text)
		guard let url = URL(string: address) else { return nil }
		self.init(url)
	}

	init?(_ repository: ASRepository) {
		guard let source = repository.website.flatMap(GitHubSource.init), source.id == repository.id else { return nil }
		self = source
	}

	static func id(owner: String, repo: String) -> String { "github.com/\(owner)/\(repo)".lowercased() }

	static let nightlyPath = "actions"

	static func isNightly(_ app: String?) -> Bool {
		guard let path = app?.split(separator: "/"), path.count > 3 else { return false }
		return path[0] == "github.com" && path[3] == nightlyPath
	}

	var id: String { Self.id(owner: owner, repo: repo) }
	var name: String { "\(owner)/\(repo)" }
	var url: URL {
		let options = [prereleases ? "prereleases=1" : nil, nightlies ? "nightlies=1" : nil].compactMap { $0 }
		return URL(string: "https://github.com/\(name)" + (options.isEmpty ? "" : "?" + options.joined(separator: "&")))!
	}

	func page(for app: String? = nil) -> URL {
		let page = app.map { Self.isNightly($0) ? "/actions" : "/releases" } ?? ""
		return URL(string: "https://github.com/\(name)\(page)")!
	}

	private var _iconURL: String { "https://github.com/\(owner).png?size=256" }
}

// MARK: - Responses
private extension GitHubSource {
	struct Repository: Decodable {
		let id: Int
		let defaultBranch: String
	}

	struct Release: Decodable {
		struct Asset: Decodable {
			let name: String
			let size: Int64
			let updatedAt: Date
			let url: String
			let browserDownloadUrl: String
			let digest: String?
		}

		let tagName: String
		let body: String?
		let draft: Bool
		let prerelease: Bool
		let publishedAt: Date?
		let assets: [Asset]
	}

	struct Artifacts: Decodable {
		struct Artifact: Decodable {
			struct Run: Decodable {
				let id: Int
				let headBranch: String?
				let headSha: String
				let headRepositoryId: Int?
			}

			let name: String
			let sizeInBytes: Int64
			let archiveDownloadUrl: String
			let expired: Bool
			let createdAt: Date
			let workflowRun: Run?
		}

		let artifacts: [Artifact]
	}
}

// MARK: - Builds
private extension GitHubBuild {
	init?(_ release: GitHubSource.Release, isPrivate: Bool) {
		let assets = release.assets.filter {
			["ipa", "tipa"].contains(($0.name as NSString).pathExtension.lowercased()) && Self._isForPhones($0.name)
		}
		guard !release.draft, !assets.isEmpty else { return nil }

		let tag = release.tagName
		let number = tag.replacingOccurrences(of: #"^([A-Za-z]+[-_/ ]+)?[vV]?(?=\d)"#, with: "", options: .regularExpression)
		// "1.2-3" and "1.2-build-3" have to compare as numbers
		let version = number.replacingOccurrences(of: #"(?<=\d)-(build-)?(?=\d)"#, with: ".", options: .regularExpression)
		let boundary = number.count > 2 ? "[0-9]" : "[A-Za-z0-9]"
		// Tags like "nightly" keep replacing their files instead of getting a new version
		let isRolling = tag.range(of: #"(?<![A-Za-z0-9])[vV]?\d+(?![A-Za-z0-9])"#, options: .regularExpression) == nil
		let date = (isRolling ? assets.map(\.updatedAt).max() : release.publishedAt) ?? .distantPast

		self.init(
			version: isRolling ? "\(tag) \(Self._day(date))" : version,
			date: date,
			notes: Self._notes(release.body ?? "", limit: 10_000 / max(1, assets.count / 5)),
			// Links to files in private repositories only work in a browser
			files: assets.map { File(name: $0.name, url: isPrivate ? $0.url : $0.browserDownloadUrl, size: $0.size,
									 sha256: Self.sha256(from: $0.digest)) },
			versionPatterns: [tag, number].map { "(?<!\(boundary))\(NSRegularExpression.escapedPattern(for: $0))(?!\(boundary))" }
		)
	}

	init?(_ artifacts: [GitHubSource.Artifacts.Artifact]) {
		let candidates = artifacts.filter { Self._isForPhones($0.name) }
		// What's inside only shows after downloading, so the clearest names win
		let apps = [#"(?i)(?<![a-z])ipa(?![a-z])"#, #"(?i)(?<![a-z])(ios|iphone)(?![a-z])"#].lazy
			.map { pattern in candidates.filter { $0.name.range(of: pattern, options: .regularExpression) != nil } }
			.first { !$0.isEmpty } ?? candidates
		guard let first = apps.first, let run = first.workflowRun else { return nil }

		let commit = String(run.headSha.prefix(7))
		self.init(
			version: "\(Self._day(first.createdAt)).\(Self._time(first.createdAt)) (\(commit))",
			date: first.createdAt,
			notes: [run.headBranch, commit].compactMap { $0 }.joined(separator: " · "),
			files: apps.map { File(name: $0.name, url: $0.archiveDownloadUrl, size: $0.sizeInBytes) },
			versionPatterns: [commit + "[0-9a-f]*"]
		)
	}

	static func _notes(_ body: String, limit: Int) -> String {
		let tags = #"</?[A-Za-z][A-Za-z0-9]{0,20}(\s[^<>]{0,500})?/?>"#
		let comments = #"<!--[\s\S]{0,2000}?-->"#
		let quotes = #"(?m)^> ?(\[!\w+\])?"#
		let text = [tags, comments, quotes].reduce(String(body.prefix(limit))) {
			$0.replacingOccurrences(of: $1, with: "", options: .regularExpression)
		}
		return MarkdownView.plainText(text)
	}

	static func _isForPhones(_ name: String) -> Bool {
		let others = ["tvos", "visionos", "watchos", "macos", "android", "windows", "linux", "dsym", "symbols", "xcarchive", "xcresult", "simulator", "sysroot", "logs", "coverage"]
		return !others.contains { name.lowercased().contains($0) }
	}

	static func _day(_ date: Date) -> String {
		date.formatted(.iso8601.year().month().day()).replacingOccurrences(of: "-", with: ".")
	}

	static func _time(_ date: Date) -> String {
		String(date.formatted(.iso8601.time(includingFractionalSeconds: false)).filter(\.isNumber).prefix(4))
	}
}

// MARK: - Catalog
extension GitHubSource {
	enum Failure: LocalizedError {
		case noApps, notFound, rateLimited, other(Int)

		var errorDescription: String? {
			switch self {
			case .noApps: .localized("No IPAs in this repository's releases.")
			case .notFound: .localized("Repository not found. Private ones need a GitHub token.")
			case .rateLimited: .localized("GitHub's hourly limit is reached. Try again later, or add a GitHub token.")
			case .other(let status): NBFetchService.NBFetchServiceError.httpError(status).errorDescription
			}
		}
	}

	func requests(page: Int = 1) throws -> RepositoryRequests {
		try RepositoryProvider.requests(for: _api(["releases"], page: page))
	}

	private func _api(_ tail: [String], page: Int? = nil) -> URL {
		RepositoryPath.url(host: "api.github.com", components: ["repos", owner, repo] + tail,
			query: page.map { [.init(name: "per_page", value: String(Self._pageSize)), .init(name: "page", value: String($0))] } ?? [])
	}

	private var _decoder: JSONDecoder {
		let decoder = JSONDecoder()
		decoder.keyDecodingStrategy = .convertFromSnakeCase
		decoder.dateDecodingStrategy = .iso8601
		return decoder
	}

	fileprivate func catalog(_ requests: RepositoryRequests, onDenial: ((RepositoryRequests.Rejection) async -> Void)?,
							 onData: ((Data) -> Void)?) async throws -> (value: ASRepository, attempt: RepositoryAttempt, anonymousPath: [URL]?) {
		let result = try await requests.fetch([Release].self, decoder: _decoder, onDenial: onDenial)
		let stable = _releases(result.value, isFirst: true, authenticated: result.attempt.isAuthenticated)
		var source = self
		source.prereleases = prereleases || stable.hasOnlyPrereleases
		var apps = _apps(from: stable.builds, id: id)
		var hasMore = stable.hasMore
		if nightlies && result.attempt.isAuthenticated {
			do {
				let builds = try await _nightlies(page: 1, requests: requests)
				apps += _apps(from: builds.builds, id: "\(id)/\(Self.nightlyPath)", suffix: "Nightly")
				hasMore = hasMore || builds.hasMore
			} catch where !apps.isEmpty {
				FileLogger.error("Could not load nightly builds", category: "sources")
			}
		}
		try Task.checkCancellation()
		guard RepositoryProvider.generation == requests.generation else { throw URLError(.userCancelledAuthentication) }
		guard !apps.isEmpty else { throw Failure.noApps }

		let data = try JSONSerialization.data(withJSONObject: [
			"identifier": id,
			"name": repo,
			"subtitle": owner,
			"website": source.url.absoluteString,
			"iconURL": _iconURL,
			"hasOlderVersions": hasMore,
			"apps": apps
		])
		let value = try JSONDecoder().decode(ASRepository.self, from: data)
		if result.attempt.isCacheable, result.anonymousPath?.allSatisfy({ $0 == result.attempt.request.url }) == true {
			onData?(data)
		}
		return (value, result.attempt, result.anonymousPath)
	}

	func versions(of app: String, page: Int, requests: RepositoryRequests) async throws -> (versions: [ASRepository.App.Version], hasMore: Bool) {
		let nightlyID = "\(id)/\(Self.nightlyPath)"
		let isNightly = Self.isNightly(app)

		let older: Page
		if isNightly {
			older = try await _nightlies(page: page, requests: requests)
		} else {
			let result = try await requests.fetch([Release].self, decoder: _decoder)
			older = _releases(result.value, isFirst: false, authenticated: result.attempt.isAuthenticated)
		}
		let versions = _apps(from: older.builds, id: isNightly ? nightlyID : id)
			.first { $0["bundleIdentifier"] as? String == app }?["versions"] ?? []
		let data = try JSONSerialization.data(withJSONObject: versions)
		return (try JSONDecoder().decode([ASRepository.App.Version].self, from: data), older.hasMore)
	}

	// MARK: Pages

	private static let _pageSize = 100

	private struct Page {
		var builds: [GitHubBuild] = []
		var hasMore = false
		var hasOnlyPrereleases = false
	}

	private func _releases(_ all: [Release], isFirst: Bool, authenticated: Bool) -> Page {
		func builds(_ releases: [Release]) -> [GitHubBuild] {
			releases.compactMap { GitHubBuild($0, isPrivate: authenticated) }.sorted { $0.date > $1.date }
		}

		var page = Page(builds: builds(prereleases ? all : all.filter { !$0.prerelease }), hasMore: all.count == Self._pageSize)
		if isFirst, page.builds.isEmpty {
			page.builds = builds(all)
			page.hasOnlyPrereleases = !page.builds.isEmpty
		}
		return page
	}

	/// Pull requests can come from anyone, so only builds of the repository's own default branch count
	private func _nightlies(page: Int, requests: RepositoryRequests) async throws -> Page {
		func authenticated(_ endpoint: URL) throws -> RepositoryRequests {
			var api = try RepositoryProvider.requests(for: endpoint)
			guard api.generation == requests.generation, api.primary.isAuthenticated else { throw URLError(.userCancelledAuthentication) }
			api.fallbacks.removeAll { !$0.isAuthenticated }
			if let agent = requests.primary.request.value(forHTTPHeaderField: "User-Agent") { api.setUserAgent(agent) }
			return api
		}
		async let metadata = authenticated(_api([])).fetch(Repository.self, decoder: _decoder)
		async let artifacts = authenticated(_api(["actions","artifacts"], page: page)).fetch(Artifacts.self, decoder: _decoder)
		let repository = try await metadata.value
		let all = try await artifacts.value.artifacts
		let own = all.filter {
			!$0.expired && $0.workflowRun?.headRepositoryId == repository.id && $0.workflowRun?.headBranch == repository.defaultBranch
		}
		let builds = Dictionary(grouping: own) { $0.workflowRun?.id }.values
			.compactMap { GitHubBuild($0.sorted { $0.createdAt > $1.createdAt }) }
		return Page(builds: builds.sorted { $0.date > $1.date }, hasMore: all.count == Self._pageSize)
	}

	private func _apps(from builds: [GitHubBuild], id: String, suffix: String? = nil) -> [[String: Any]] {
		builds.apps(in: repo).map { app in
			let versions = app.versions.map { version -> [String: Any] in
				var entry: [String: Any] = [
					"version": version.name,
					"date": version.build.date.ISO8601Format(),
					"localizedDescription": version.build.notes,
					"downloadURL": version.file.url,
					"size": version.file.size
				]
				entry["sha256"] = version.file.sha256
				return entry
			}

			var entry: [String: Any] = [
				"bundleIdentifier": app.key.isEmpty ? id : "\(id)/\(app.key)",
				"name": [app.name, suffix].compactMap { $0 }.joined(separator: " "),
				"subtitle": name,
				"developerName": owner,
				"iconURL": _iconURL,
				"versions": versions
			]
			for key in ["version", "downloadURL", "size", "sha256"] { entry[key] = versions.first?[key] }
			entry["versionDate"] = versions.first?["date"]
			return entry
		}
	}

}

// MARK: - Fetching
extension RepositoryRequests {
	func fetchCatalog(from url: URL, onDenial: ((Rejection) async -> Void)? = nil, onData: ((Data) -> Void)? = nil)
	async throws -> (value: ASRepository, attempt: RepositoryAttempt, anonymousPath: [URL]?) {
		if primary.premiumAttempt == nil, let source = GitHubSource(url) {
			return try await source.catalog(self, onDenial: onDenial, onData: onData)
		}
		let result = try await fetch(ASRepository.self, onDenial: onDenial, onData: onData)
		return (result.value, result.attempt, result.anonymousPath)
	}
}

extension ASRepository.App {
	/// Apps from GitHub have a made up identifier
	var bundleID: String? { id.flatMap { $0.contains("/") ? nil : $0 } }
	var realIdentifier: String? { bundleID ?? id.flatMap(GitHubAppInfo.identifier) }
}
