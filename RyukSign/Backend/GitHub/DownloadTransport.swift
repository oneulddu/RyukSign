import Foundation
import NimbleJSON

struct DownloadTransport {
	let request: URLRequest
	let freshOnResume: Bool
	let nextRequests: RepositoryRequests?
	let premiumAttempt: PremiumAuthority.AttemptKind?
	let assetTrace: CatalogRedirectTrace

	var requiresForeground: Bool {
		// Background HTTP sessions always follow redirects outside the process. Even an
		// unsigned HTTPS URL can redirect to one of the app's allowed cleartext hosts.
		["https", "http"].contains(request.url?.scheme?.lowercased()) || Self.sensitive(request)
	}

	func session(inBackground: Bool, foreground: URLSession, background: URLSession) -> URLSession {
		inBackground && !requiresForeground ? background : foreground
	}

	static func sensitive(_ request: URLRequest) -> Bool {
		hasCredentials(request) || request.url?.query != nil || request.url?.user != nil || request.url?.password != nil
	}

	static func hasCredentials(_ request: URLRequest) -> Bool {
		credentialHeaders.contains { request.value(forHTTPHeaderField: $0) != nil }
	}
	static let credentialHeaders = AuthRedirectPolicy.credentialHeaders

	static func resolve(_ url: URL, browserURL: URL? = nil, resumedReleaseLookup: RepositoryRequests? = nil,
						validatesRedirects: Bool = false, protectResume: () -> Void = {},
						willReleaseLookup: (RepositoryRequests) throws -> Void = { _ in },
						willProbe: (RepositoryRequests?) throws -> Void = { _ in }) async throws -> Self {
		var candidates: RepositoryRequests
		if let kind = PremiumAuthority.normal(url) {
			var request = URLRequest(url: url)
			RyukSignAPI.applyAuthHeaders(to: &request)
			candidates = try RepositoryRequests(primary: RepositoryAttempt(url, access: .premium(request.value(forHTTPHeaderField: "ryukSignUUID"), kind), headers: request.allHTTPHeaderFields ?? [:], cacheable: false))
		} else {
			candidates = try RepositoryProvider.requests(for: url)
		}

		var probe = !candidates.fallbacks.isEmpty
		let protectedRequest = candidates.primary.isAuthenticated || sensitive(candidates.primary.request)
		if protectedRequest { protectResume() }
		var browser = browserURL
		var completedLookup = false
		var lookupPath: [URL]? = resumedReleaseLookup == nil ? [url] : nil
		if let parts = try releaseParts(url) {
			probe = true
			protectResume()
			if !RyukSignAPI.isPremiumSource(url), resumedReleaseLookup != nil || RepositoryProvider.github.token != nil {
				let repo = try GitHubRepository(parts.prefix(2).joined(separator: "/"))
				let releasePath = parts[3] == "latest" ? ["latest"] : ["tags", parts[4]]
				let api = RepositoryPath.url(host: "api.github.com", components: repo.api + ["releases"] + releasePath)
				let lookup = try resumedReleaseLookup ?? RepositoryProvider.requests(for: api)
				let result: (value: GitHubRelease, attempt: RepositoryAttempt, finalURL: URL?, anonymousPath: [URL]?)?
				do {
					result = try await lookup.fetch(GitHubRelease.self, willAttempt: { cursor in
						if cursor.primary.isAuthenticated { lookupPath = nil }
						else { try willReleaseLookup(cursor) }
					})
				} catch let failure as RepositoryRequests.Failure where (failure.cause as? NBHTTPFailure)?.deniesAccess == true {
					result = nil
				}
				let web = RepositoryPath.url(host: "github.com", components: parts)
				lookupPath = lookupPath.flatMap { prefix in result?.anonymousPath.map { prefix + $0 } }
				if let result, let asset = result.value.assets.first(where: { $0.name == parts[5] }) {
					let assetURL = GitHubDownload(repository: repo, release: result.value, asset: asset).url
					candidates = result.attempt.isAuthenticated ? try RepositoryProvider.requests(for: assetURL) :
						try RepositoryRequests(primary: RepositoryAttempt(assetURL, cacheable: false), fallbacks: [RepositoryAttempt(web, cacheable: false)])
					browser = web
				} else {
					candidates = try RepositoryRequests(primary: RepositoryAttempt(web, cacheable: false))
				}
				completedLookup = true
			}
		} else if candidates.primary.representation == .asset {
			probe = true
		} else if AuthRedirectPolicy.isHTTPS(url, host: "gitlab.com") {
			probe = probe || (url.path.contains("/-/releases/") && url.path.contains("/downloads/"))
		}
		if candidates.primary.representation == .asset, candidates.primary.isAuthenticated,
		   let browser, let parts = try releaseParts(browser),
		   let api = candidates.primary.request.url,
		   try RepositoryPath.segments(api)[1...2].map({ $0.lowercased() }) == parts.prefix(2).map({ $0.lowercased() }) {
			try RepositoryProvider.validateSource(browser)
			candidates.fallbacks.removeAll { !$0.isAuthenticated }
			candidates.fallbacks.append(try RepositoryAttempt(browser, cacheable: false, authoritative: false))
		}
		if probe { protectResume() }
		let direct = validatesRedirects && !completedLookup && resumedReleaseLookup == nil &&
			candidates.fallbacks.isEmpty && !protectedRequest
		do {
			return try await prepare(candidates, probe: probe && !direct, freshOnResume: probe,
									 keepInitialCursor: completedLookup, lookupPath: lookupPath, willProbe: willProbe)
		}
		catch let failure as RepositoryRequests.Failure { throw failure.cause }
	}

	static func prepare(_ candidates: RepositoryRequests, probe: Bool, freshOnResume: Bool = false,
						keepInitialCursor: Bool = true, lookupPath: [URL]? = [],
						willProbe: (RepositoryRequests?) throws -> Void = { _ in }) async throws -> Self {
		let result = try await candidates.perform(willAttempt: { cursor in
			if probe { try willProbe(keepInitialCursor || cursor.fallbacks.count < candidates.fallbacks.count ? cursor : nil) }
		}) { attempt in
			var request = attempt.request
			request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
			request.networkServiceType = .responsiveData
			request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
			let trace = CatalogRedirectTrace(attempt, prefix: lookupPath, follow: false)
			guard probe else { return (request, trace) }
			if let kind = attempt.premiumAttempt, !kind.retains(request.url!, request.url!) { throw URLError(.userCancelledAuthentication) }
			let (stream, response) = try await probeSession.bytes(for: request, delegate: trace)
			defer { stream.task.cancel() }
			guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
			if (300..<400).contains(http.statusCode) {
				guard let location = http.value(forHTTPHeaderField: "Location"), let target = URL(string: location, relativeTo: request.url)?.absoluteURL,
					  let safe = redirectRequest(request, target: target, attempt: attempt.premiumAttempt) else { throw RepositoryError.invalidURL }
				request = safe
			} else if !(200..<300).contains(http.statusCode) { throw NBHTTPFailure(http) }
			trace.recordHop(from: http.url, request: request)
			return (request, trace)
		}
		let (request, trace) = result.value
		return Self(request: request, freshOnResume: freshOnResume || probe || candidates.primary.isAuthenticated || sensitive(request),
					nextRequests: result.remaining, premiumAttempt: request.value(forHTTPHeaderField: "ryukSignUUID") == nil ? nil : result.attempt.premiumAttempt,
					assetTrace: trace)
	}

	private static func releaseParts(_ url: URL) throws -> [String]? {
		guard AuthRedirectPolicy.isHTTPS(url, host: "github.com") else { return nil }
		let parts = try RepositoryPath.segments(url)
		guard parts.count == 6, parts.allSatisfy({ !$0.isEmpty }), parts[2] == "releases",
			  parts[3] == "download" || (parts[3] == "latest" && parts[4] == "download") else { return nil }
		return parts
	}

	static func redirectRequest(_ request: URLRequest, target: URL, attempt: PremiumAuthority.AttemptKind? = nil) -> URLRequest? {
		var next = request
		next.url = target
		return redirected(from: request.url, to: next, attempt: attempt)
	}

	static func redirected(from source: URL?, to request: URLRequest, attempt: PremiumAuthority.AttemptKind?) -> URLRequest? {
		AuthRedirectPolicy.redirected(from: source, to: request, shouldRetainPremiumHeader: { attempt?.retains($0, $1) == true })
	}

	private static let probeSession: URLSession = {
		let configuration = URLSessionConfiguration.ephemeral
		configuration.httpCookieStorage = nil
		configuration.urlCredentialStorage = nil
		configuration.urlCache = nil
		return URLSession(configuration: configuration)
	}()
}
