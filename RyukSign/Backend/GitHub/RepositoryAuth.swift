import Foundation
import Security
import OSLog
import NimbleJSON

struct GitHubToken: Codable, Identifiable, Hashable {
	var id = UUID()
	var name: String
	let value: String
}

struct GitHubCredentials: Codable {
	var tokens: [GitHubToken] = []
	var sources: [String: UUID] = [:]

	func candidates(for source: String?) -> [String] {
		guard let source else { return tokens.prefix(1).map(\.value) }
		let selected = sources[source]
		return (tokens.filter { $0.id == selected } + tokens.filter { $0.id != selected }).map(\.value)
	}
}

enum RepositoryProvider: String, CaseIterable {
	case github = "GitHub", gitlab = "GitLab"

	static let didChange = Notification.Name("RyukSign.repositoryTokenChanged")
	private static let generationLock = NSLock()
	private static var revision = UUID()
	static var generation: UUID { generationLock.withLock { revision } }

	var keychainQuery: [String: Any] {
		[kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "RyukSign." + rawValue.lowercased(),
		 kSecAttrAccount as String: "token"]
	}

	private func readData() throws -> Data? {
		var query = keychainQuery
		query[kSecReturnData as String] = true
		var item: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &item)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess, let data = item as? Data else { throw RepositoryError.keychain(status) }
		return data
	}

	static func gitHubCredentials() throws -> GitHubCredentials {
		guard let data = try github.readData() else { return GitHubCredentials() }
		// Legacy tokens were printable ASCII. Upgrade the same item atomically on the first edit.
		if data.first == 0 { return try JSONDecoder().decode(GitHubCredentials.self, from: data.dropFirst()) }
		let value = String(decoding: data, as: UTF8.self)
		try validateToken(value)
		let legacy = GitHubToken(id: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, name: github.rawValue, value: value)
		return GitHubCredentials(tokens: [legacy])
	}

	@MainActor static func editGitHub(_ edit: (inout GitHubCredentials) throws -> Void) throws {
		var credentials = try gitHubCredentials()
		try edit(&credentials)
		for token in credentials.tokens { try validateToken(token.value) }
		let data = credentials.tokens.isEmpty ? nil : try Data([0]) + JSONEncoder().encode(credentials)
		try github.write(data)
	}

	var token: String? {
		if self == .github { return try? Self.gitHubCredentials().tokens.first?.value }
		guard let data = try? readData() else { return nil }
		return String(data: data, encoding: .utf8)
	}

	static func validateToken(_ token: String) throws {
		if token.isEmpty || !token.utf8.allSatisfy({ (33...126).contains($0) }) { throw RepositoryError.invalidToken }
	}

	@MainActor func setToken(_ token: String?) throws {
		if let token { try Self.validateToken(token) }
		try write(token.map { Data($0.utf8) })
	}

	@MainActor private func write(_ data: Data?) throws {
		try CredentialEpoch.advance()
		let query = keychainQuery
		var status: OSStatus
		if let data {
			let attributes: [String: Any] = [kSecValueData as String: data,
				kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
			status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
			if status == errSecItemNotFound {
				status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
			}
		} else {
			status = SecItemDelete(query as CFDictionary)
			if status == errSecItemNotFound { status = errSecSuccess }
		}
		guard status == errSecSuccess else { throw RepositoryError.keychain(status) }
		Self.generationLock.withLock { Self.revision = UUID() }
		NotificationCenter.default.post(name: Self.didChange, object: self)
	}

	static func provider(for url: URL) -> Self? {
		if AuthRedirectPolicy.isHTTPS(url, host: "api.github.com") || AuthRedirectPolicy.isHTTPS(url, host: "raw.githubusercontent.com") { return .github }
		if AuthRedirectPolicy.isHTTPS(url, host: "gitlab.com") { return .gitlab }
		return nil
	}

	static func request(_ url: URL, read: ((Self) -> String?)? = nil) throws -> URLRequest {
		try requests(for: url, read: read).primary.request
	}

	static func validateSource(_ url: URL) throws {
		if SourceURLPolicy.unsafe(url) { throw RepositoryError.embeddedCredentials }
	}

	static func requests(for url: URL, read: ((Self) -> String?)? = nil) throws -> RepositoryRequests {
		var target = url
		var anonymous: URL
		var rawWithToken = false
		let revision = generation
		var provider = provider(for: url)
		if AuthRedirectPolicy.isHTTPS(url, host: "github.com") {
			let parts = try RepositoryPath.segments(url)
			if parts.count >= 5 && ["raw", "blob"].contains(parts[2]) {
				target = RepositoryPath.url(host: "raw.githubusercontent.com", components: Array(parts.prefix(2)) + parts.dropFirst(3))
				provider = .github
			}
		}
		guard let provider else {
			return try RepositoryRequests(primary: RepositoryAttempt(target), generation: revision)
		}
		var parts = try RepositoryPath.segments(target)
		let tokens: [String]
		if let read {
			tokens = [read(provider)].compactMap { $0 }
		} else if provider == .github {
			let path = AuthRedirectPolicy.isHTTPS(target, host: "raw.githubusercontent.com") ? parts[...] :
				(parts.first == "repos" ? parts.dropFirst() : [])
			let source = path.count >= 2 ? "github.com/" + path.prefix(2).joined(separator: "/").lowercased() : nil
			tokens = try gitHubCredentials().candidates(for: source)
		} else {
			tokens = [provider.token].compactMap { $0 }
		}
		guard !tokens.isEmpty else { return try RepositoryRequests(primary: RepositoryAttempt(target), generation: revision) }
		anonymous = target
		if AuthRedirectPolicy.isHTTPS(target, host: "raw.githubusercontent.com") {
			guard parts.count >= 4 else { throw RepositoryError.invalidURL }
			anonymous = RepositoryPath.url(host: "raw.githubusercontent.com", components: parts)
			rawWithToken = true
			let repo = Array(parts.prefix(2))
			parts.removeFirst(2)
			if parts.starts(with: ["refs","heads"]) || parts.starts(with: ["refs","tags"]) { parts.removeFirst(2) }
			guard parts.count >= 2 else { throw RepositoryError.invalidURL }
			target = RepositoryPath.url(host: "api.github.com", components: ["repos"] + repo + ["contents"] + parts.dropFirst(),
										query: [URLQueryItem(name: "ref", value: parts[0])])
		} else if provider == .gitlab {
			target = GitLabAuth.apiURL(for: target, parts: parts)
		}
		let access = RepositoryAttempt.Access.provider(provider, revision)
		func authorized(_ endpoint: URL, token: String) throws -> RepositoryAttempt {
			let headers = [provider == .github ? "Authorization" : "PRIVATE-TOKEN": provider == .github ? "Bearer " + token : token]
			return try RepositoryAttempt(endpoint, access: access, headers: headers, cacheable: false, authoritative: !rawWithToken || endpoint == anonymous)
		}
		if var components = URLComponents(url: anonymous, resolvingAgainstBaseURL: false), let items = components.queryItems,
		   items.contains(where: { SourceURLPolicy.credentialParameters.contains($0.name.lowercased()) }) {
			let retained = items.filter { !SourceURLPolicy.credentialParameters.contains($0.name.lowercased()) }
			components.queryItems = retained.isEmpty ? nil : retained
			guard let clean = components.url else { throw RepositoryError.invalidURL }
			anonymous = clean
		}
		var fallbacks = try tokens.dropFirst().map { try authorized(target, token: $0) }
		fallbacks.append(try RepositoryAttempt(anonymous, cacheable: false))
		if rawWithToken {
			fallbacks += try tokens.map { try authorized(anonymous, token: $0) }
		}
		return try RepositoryRequests(primary: authorized(target, token: tokens[0]),
									  fallbacks: fallbacks, generation: revision)
	}
}

struct RepositoryAttempt {
	enum Access: Equatable { case anonymous, provider(RepositoryProvider, UUID), premium(String?, PremiumAuthority.AttemptKind) }
	enum Representation: String { case raw = "application/vnd.github.raw+json", asset = "application/octet-stream", json = "application/vnd.github+json" }
	fileprivate(set) var request: URLRequest
	let access: Access
	let representation: Representation?
	let isCacheable: Bool
	let authoritative: Bool
	var isAuthenticated: Bool { access != .anonymous }
	var premiumAttempt: PremiumAuthority.AttemptKind? {
		if case let .premium(_, kind) = access { return kind }
		return nil
	}

	init(_ url: URL, access: Access = .anonymous, headers: [String: String] = [:], cacheable: Bool = true, authoritative: Bool = true) throws {
		self.access = access
		self.authoritative = authoritative
		isCacheable = cacheable && access == .anonymous
		if AuthRedirectPolicy.isHTTPS(url, host: "api.github.com") {
			let parts = try RepositoryPath.segments(url)
			if parts.count >= 5, parts.first == "repos", parts[3] == "contents", parts.allSatisfy({ !$0.isEmpty }) {
				representation = .raw
			} else if parts.count == 6, parts.first == "repos", parts.allSatisfy({ !$0.isEmpty }), parts[3...4] == ["releases", "assets"],
					  parts[5].utf8.allSatisfy({ (48...57).contains($0) }) {
				representation = .asset
			} else { representation = .json }
		} else { representation = nil }
		var r = URLRequest(url: url)
		r.allHTTPHeaderFields = headers
		r.setValue(representation?.rawValue, forHTTPHeaderField: "Accept")
		if !isCacheable { r.setValue("no-store", forHTTPHeaderField: "Cache-Control") }
		request = r
	}
}

struct RepositoryRequests {
	private static let log = Logger(subsystem: "com.ryuksign.network", category: "RepositoryRequests")
	private(set) var primary: RepositoryAttempt
	var fallbacks: [RepositoryAttempt] = []
	mutating func setUserAgent(_ userAgent: String) {
		primary.request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
		for index in fallbacks.indices {
			fallbacks[index].request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
		}
	}
	var generation = RepositoryProvider.generation
	struct Context: Equatable {
		let generation: UUID
		let access: RepositoryAttempt.Access
	}
	var context: Context { .init(generation: generation, access: primary.access) }
	struct Rejection {
		let authenticated: Bool
		let authoritative: Bool
		let response: NBHTTPFailure
		func revokes(privateSnapshot: Bool) -> Bool {
			response.deniesAccess && authenticated == privateSnapshot && (authoritative || (authenticated && response.status == 401))
		}
	}
	struct Failure: LocalizedError {
		let cause: Error
		let rejections: [Rejection]
		var observedPath: [URL]? = []
		var deniesPublication: Bool {
			if observedPath == nil { return true }
			if case RepositoryError.refusedRedirect = cause { return true }
			if let http = cause as? NBHTTPFailure, http.deniesAccess { return true }
			return rejections.contains { $0.authoritative && !$0.authenticated && $0.response.deniesAccess }
		}
		var errorDescription: String? {
			if let http = cause as? NBHTTPFailure { return http.errorDescription }
			if let repository = cause as? RepositoryError { return repository.errorDescription }
			return "Repository request failed (\((cause as NSError).code))."
		}
	}

	func perform<T>(onDenial: ((Rejection) async -> Void)? = nil, willAttempt: (Self) throws -> Void = { _ in },
					_ send: (RepositoryAttempt) async throws -> T) async throws -> (value: T, attempt: RepositoryAttempt, remaining: Self?) {
		var cursor = self
		var rejections: [Rejection] = []
		while true {
			try Task.checkCancellation()
			let attempt = cursor.primary
			if generation != RepositoryProvider.generation {
				throw URLError(.userCancelledAuthentication)
			}
			if let kind = attempt.premiumAttempt, !kind.retains(attempt.request.url!, attempt.request.url!) {
				throw URLError(.userCancelledAuthentication)
			}
			try willAttempt(cursor)
			let remaining = cursor.fallbacks.first.map { Self(primary: $0, fallbacks: Array(cursor.fallbacks.dropFirst()), generation: generation) }
			do {
				let result = try await send(attempt)
				guard generation == RepositoryProvider.generation else { throw URLError(.userCancelledAuthentication) }
				return (result, attempt, remaining)
			}
			catch {
				let failure = error as? NBHTTPFailure
				if let failure {
					let result = Rejection(authenticated: attempt.isAuthenticated, authoritative: attempt.authoritative, response: failure)
					rejections.append(result)
					if failure.deniesAccess { await onDenial?(result) }
				}
				guard failure?.deniesAccess == true, let remaining else { throw Failure(cause: error, rejections: rejections) }
				cursor = remaining
			}
		}
	}

	func fetch<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder(), willAttempt: (Self) throws -> Void = { _ in }, onDenial: ((Rejection) async -> Void)? = nil, onData: ((Data) -> Void)? = nil, onResponse: ((HTTPURLResponse) -> Void)? = nil) async throws -> (value: T, attempt: RepositoryAttempt, finalURL: URL?, anonymousPath: [URL]?) {
		var observedPath: [URL]? = []
		func read(_ attempt: RepositoryAttempt) async throws -> (T, URL?, [URL]?) {
			var request = attempt.request
			request.timeoutInterval = 30
			let trace = CatalogRedirectTrace(attempt)
			var lastURL = request.url
			defer {
				if !attempt.isAuthenticated || trace.sawRedirect || lastURL != request.url {
					if let path = trace.anonymousPath(endingAt: lastURL) { observedPath?.append(contentsOf: path) }
					else { observedPath = nil }
				}
			}
			let bytes: Data, response: URLResponse
			do { (bytes, response) = try await NBFetchService.uncachedData(for: request, delegate: trace) }
			catch {
				if trace.refusedRedirect { throw RepositoryError.refusedRedirect }
				throw error
			}
			guard !trace.refusedRedirect else { throw RepositoryError.refusedRedirect }
			lastURL = response.url
			guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
			guard (200..<300).contains(http.statusCode) else {
				Self.log.error("Catalog HTTP \(http.statusCode, privacy: .public) \(request.url?.host ?? "", privacy: .public)")
				throw NBHTTPFailure(http)
			}
			if let kind = attempt.premiumAttempt, !kind.retains(request.url!, request.url!) { throw URLError(.userCancelledAuthentication) }
			let value: T
			do { value = try decoder.decode(T.self, from: bytes) }
			catch {
				Self.log.error("Catalog PARSE FAIL \(request.url?.host ?? "", privacy: .public)")
				throw error
			}
			onResponse?(http)
			let path = trace.anonymousPath(endingAt: http.url)
			if path?.allSatisfy({ $0 == request.url }) == true { onData?(bytes) }
			return (value, http.url, path)
		}
		do {
			let result = try await perform(onDenial: onDenial, willAttempt: willAttempt, read)
			return (result.value.0, result.attempt, result.value.1, result.value.2)
		} catch var failure as Failure {
			failure.observedPath = observedPath
			throw failure
		}
	}
}

final class CatalogRedirectTrace: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
	private let lock = NSLock()
	private var hops: [URL]?
	private var premium: PremiumAuthority.AttemptKind?
	private var refused = false
	private var redirected = false
	private var authorization: String?
	var refusedRedirect: Bool { lock.withLock { refused } }
	var sawRedirect: Bool { lock.withLock { redirected } }
	private let follow: Bool

	init(_ attempt: RepositoryAttempt, prefix: [URL]? = [], follow: Bool = true) {
		self.follow = follow
		premium = attempt.premiumAttempt
		authorization = attempt.request.value(forHTTPHeaderField: "Authorization")
		if !attempt.isAuthenticated, let prefix, let url = Self.clean(attempt.request) { hops = prefix + [url] }
	}
	private static func clean(_ request: URLRequest) -> URL? {
		guard let url = request.url, !SourceURLPolicy.unsafe(url),
			  !AuthRedirectPolicy.credentialHeaders.union(["proxy-authorization"]).contains(where: { request.value(forHTTPHeaderField: $0) != nil }) else { return nil }
		return url
	}
	func anonymousPath(endingAt final: URL?) -> [URL]? {
		lock.withLock {
			guard let hops, let final, !SourceURLPolicy.unsafe(final) else { return nil }
			return hops + [final]
		}
	}
	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
		guard follow else { completionHandler(nil); return }
		let next = lock.withLock {
			redirected = true
			if Self.clean(request) == nil { hops = nil }
			var proposed = request
			if let authorization { proposed.setValue(authorization, forHTTPHeaderField: "Authorization") }
			let safe = AuthRedirectPolicy.redirected(from: response.url, to: proposed, shouldRetainPremiumHeader: { self.premium?.retains($0, $1) == true })
			authorization = safe?.value(forHTTPHeaderField: "Authorization")
			if safe == nil { refused = true }
			if safe?.value(forHTTPHeaderField: "ryukSignUUID") == nil { premium = nil }
			return safe
		}
		recordHop(from: response.url, request: next)
		if next == nil { task.cancel() }
		completionHandler(next)
	}
	func recordHop(from: URL?, request: URLRequest?) {
		lock.withLock {
			if let from, !SourceURLPolicy.unsafe(from), let request, let url = Self.clean(request) { hops?.append(contentsOf: [from, url]) }
			else { hops = nil }
		}
	}
	func recordChallenge(_ method: String) {
		if method != NSURLAuthenticationMethodServerTrust { lock.withLock { hops = nil } }
	}
	func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
					completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
		recordChallenge(challenge.protectionSpace.authenticationMethod)
		completionHandler(.performDefaultHandling, nil)
	}
}

enum RepositoryError: LocalizedError {
	case invalidURL, invalidToken, keychain(OSStatus), http(Int), noAsset, alreadyAdded, embeddedCredentials, refusedRedirect
	var errorDescription: String? {
		switch self {
		case .invalidURL: "Invalid repository URL or path."
		case .refusedRedirect: "The repository redirected to an unsafe URL."
		case .embeddedCredentials: "Remove credentials from the source URL and enter your token in Settings → Repository Access."
		case .alreadyAdded: "Repository already added."
		case .invalidToken: "Enter a valid personal access token."
		case .keychain(let status): "Keychain operation failed (\(status))."
		case .http(let status): "Repository request failed (HTTP \(status)). Check repository access and token permissions."
		case .noAsset: "No matching installable release asset was found."
		}
	}
}

enum RepositoryPath {
	static func segments(_ url: URL) throws -> [String] {
		let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
		var parts: [String] = []
		for segment in encoded.split(separator: "/", omittingEmptySubsequences: false).dropFirst() {
			let allowsSlash = (AuthRedirectPolicy.isHTTPS(url, host: "gitlab.com") && parts.starts(with: ["api","v4","projects"]) &&
				(parts.count == 3 || parts.suffix(2) == ["repository","files"])) ||
				(AuthRedirectPolicy.isHTTPS(url, host: "github.com") && parts.count == 4 && parts.suffix(2) == ["releases","download"]) ||
				(AuthRedirectPolicy.isHTTPS(url, host: "api.github.com") && parts.count == 5 && parts.suffix(2) == ["releases","tags"])
			guard let part = segment.removingPercentEncoding,
				  (!part.contains("/") || allowsSlash), !part.contains("\\"), !part.contains("%"),
				  part.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }),
				  part.rangeOfCharacter(from: .controlCharacters) == nil else { throw RepositoryError.invalidURL }
			parts.append(part)
		}
		if parts.last == "" { parts.removeLast() }
		return parts
	}

	static func url(host: String, components: [String], query: [URLQueryItem] = []) -> URL {
		var parts = URLComponents()
		parts.scheme = "https"
		parts.host = host
		parts.percentEncodedPath = "/" + components.map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))! }.joined(separator: "/")
		parts.queryItems = query.isEmpty ? nil : query
		return parts.url!
	}
}

enum GitLabAuth {
	static func apiURL(for url: URL, parts: [String]) -> URL {
		guard !parts.starts(with: ["api","v4"]), let i = parts.firstIndex(of: "-"), i >= 2, parts.count > i + 2 else { return url }
		let project = ["api","v4","projects",parts[..<i].joined(separator: "/")]
		let rest = Array(parts.dropFirst(i + 2))
		switch parts[i + 1] {
		case "raw" where rest.count >= 2:
			return RepositoryPath.url(host: "gitlab.com", components: project + ["repository","files",rest.dropFirst().joined(separator: "/"),"raw"],
										 query: [URLQueryItem(name: "ref", value: rest[0])])
		case "releases" where rest.count >= 3 && rest[1] == "downloads":
			return RepositoryPath.url(host: "gitlab.com", components: project + ["releases"] + rest)
		default: return url
		}
	}
}
