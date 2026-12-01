import Foundation
import NimbleJSON

struct GitHubRepository: Identifiable, Hashable {
	let id: String
	var source: String { "https://github.com/" + id }
	var api: [String] { ["repos"] + id.split(separator: "/").map(String.init) }

	init(_ input: String) throws {
		let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
		let address = text.contains("://") ? text : (text.hasPrefix("github.com/") ? "https://" : "https://github.com/") + text
		guard let url = URL(string: address), AuthRedirectPolicy.isHTTPS(url, host: "github.com"),
			  url.query == nil, url.fragment == nil else { throw RepositoryError.invalidURL }
		var parts = try RepositoryPath.segments(url)
		if !text.contains("://"), !text.hasPrefix("github.com/"), parts.first?.contains(".") == true { throw RepositoryError.invalidURL }
		if parts.last == "releases", parts.count == 3 { parts.removeLast() }
		guard parts.count == 2 else { throw RepositoryError.invalidURL }
		if parts[1].hasSuffix(".git") { parts[1].removeLast(4) }
		guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
			$0.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45,46,95].contains($0) } })
		else { throw RepositoryError.invalidURL }
		id = parts.joined(separator: "/").lowercased()
	}
}

struct GitHubRelease: Decodable, Identifiable {
	let snapshotID = UUID()
	let id: Int64
	let tag_name: String
	let name: String?
	let body: String?
	let draft: Bool
	let prerelease: Bool
	let assets: [Asset]

	struct Asset: Decodable, Identifiable {
		let id: Int64
		let name: String
		var browser_download_url: URL? = nil
		var size: Int?
		var downloadCount: Int?
		var digest: String?
		enum CodingKeys: String, CodingKey {
			case id, name, browser_download_url, size, digest
			case downloadCount = "download_count"
		}
		var installable: Bool { ["ipa","tipa"].contains((name as NSString).pathExtension.lowercased()) }
	}
}

struct GitHubDownload: Identifiable {
	let repository: GitHubRepository
	let release: GitHubRelease
	let asset: GitHubRelease.Asset
	var id: String { "\(repository.id)/\(asset.id)" }
	var url: URL { RepositoryPath.url(host: "api.github.com", components: repository.api + ["releases","assets",String(asset.id)]) }
	var origin: AppOrigin {
		AppOrigin(source: repository.source, appID: Self.originID(repository, name: asset.name, prerelease: release.prerelease), name: asset.name, version: release.tag_name)
	}

	private static func originID(_ repo: GitHubRepository, name: String, prerelease: Bool) -> String {
		repo.source + (prerelease ? "/prerelease/" : "/release/") + name
	}

	static func update(for origin: AppOrigin, in repository: GitHubRepository, releases: [GitHubRelease],
					   newer: (String, String) -> Bool) -> Self? {
		guard origin.source == repository.source, let tag = origin.version, let name = origin.name else { return nil }
		let includePrereleases = origin.appID == originID(repository, name: name, prerelease: true)
		guard includePrereleases || origin.appID == originID(repository, name: name, prerelease: false) else { return nil }
		func pattern(_ name: String, _ version: String) -> String {
			let token = version.lowercased().drop(while: { $0 == "v" })
			guard !token.isEmpty else { return name.lowercased() }
			let pattern = "(?<![a-z0-9])v?" + NSRegularExpression.escapedPattern(for: String(token)) + "(?![a-z0-9])"
			return name.lowercased().replacingOccurrences(of: pattern, with: "", options: .regularExpression)
		}
		for release in releases where !release.draft && (includePrereleases || !release.prerelease) && newer(release.tag_name, tag) {
			let assets = release.assets.filter(\.installable)
			let matches = assets.filter { pattern($0.name, release.tag_name) == pattern(name, tag) }
			if let asset = assets.first(where: { $0.name == name }) ?? (matches.count == 1 ? matches[0] : nil) {
				return Self(repository: repository, release: release, asset: asset)
			}
		}
		return nil
	}
}

enum GitHubClient {
	static func releases(_ repository: GitHubRepository, onDenial: ((RepositoryRequests.Rejection) async -> Void)? = nil) async throws -> (items: [GitHubRelease], authenticated: Bool) {
		let url = RepositoryPath.url(host: "api.github.com", components: repository.api + ["releases"], query: [.init(name: "per_page", value: "100")])
		let result = try await get([GitHubRelease].self, requests: RepositoryProvider.requests(for: url), onDenial: onDenial)
		return (result.value.filter { !$0.draft && $0.assets.contains(where: \.installable) }, result.authenticated)
	}

	static func get<T: Decodable>(_ type: T.Type, requests: RepositoryRequests, onDenial: ((RepositoryRequests.Rejection) async -> Void)? = nil,
								  willAttempt: (RepositoryRequests) throws -> Void = { _ in }) async throws -> (value: T, authenticated: Bool) {
		let result = try await requests.perform(onDenial: onDenial, willAttempt: willAttempt) { attempt in
			let (data, response) = try await NBFetchService.uncachedData(for: attempt.request)
			guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
			guard (200..<300).contains(http.statusCode) else { throw NBHTTPFailure(http) }
			return try JSONDecoder().decode(type, from: data)
		}
		return (result.value, result.attempt.isAuthenticated)
	}
}
