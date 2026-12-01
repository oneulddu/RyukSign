import Foundation

public struct NBHTTPFailure: LocalizedError {
	public let status: Int
	public let rateLimited: Bool

	public init(_ response: HTTPURLResponse) {
		status = response.statusCode
		rateLimited = status == 429 || (status == 403 && (response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
			response.value(forHTTPHeaderField: "Retry-After") != nil))
	}

	public var permitsAnonymousAttempt: Bool { [401, 403, 404].contains(status) }
	public var deniesAccess: Bool { permitsAnonymousAttempt && !rateLimited }
	public var errorDescription: String? { "Server returned HTTP \(status)." }
}

public enum AuthRedirectPolicy {
	public static let credentialHeaders: Set<String> = ["authorization", "private-token", "ryuksignuuid", "cookie", "x-api-key"]

	public static func isHTTPS(_ url: URL, host: String) -> Bool {
		url.scheme?.lowercased() == "https" && url.host?.lowercased() == host &&
			(url.port ?? 443) == 443 && url.user == nil && url.password == nil
	}

	public static func redirected(from source: URL?, to proposed: URLRequest,
								  shouldRetainPremiumHeader: ((URL, URL) -> Bool)? = nil) -> URLRequest? {
		guard let source, let target = proposed.url, let scheme = target.scheme?.lowercased(),
			  ["http", "https"].contains(scheme), target.host != nil,
			  target.user == nil, target.password == nil else { return nil }
		let oldScheme = source.scheme?.lowercased()
		guard oldScheme != "https" || scheme == "https" else { return nil }
		var request = proposed
		if scheme != oldScheme || target.host?.lowercased() != source.host?.lowercased() ||
			(target.port ?? (scheme == "https" ? 443 : 80)) != (source.port ?? (oldScheme == "https" ? 443 : 80)) {
			for header in credentialHeaders {
				request.setValue(nil, forHTTPHeaderField: header)
			}
		}
		if request.value(forHTTPHeaderField: "ryukSignUUID") != nil, shouldRetainPremiumHeader?(source, target) != true {
			request.setValue(nil, forHTTPHeaderField: "ryukSignUUID")
		}
		return request
	}

	public static func follow(_ task: URLSessionTask, response: HTTPURLResponse, request: URLRequest,
							  shouldRetainPremiumHeader: ((URL, URL) -> Bool)? = nil,
							  completion: @escaping (URLRequest?) -> Void) {
		let safe = redirected(from: response.url, to: request, shouldRetainPremiumHeader: shouldRetainPremiumHeader)
		if safe == nil { task.cancel() }
		completion(safe)
	}
}

final class AuthRedirectDelegate: NSObject, URLSessionTaskDelegate {
	private var shouldRetainPremiumHeader: (@Sendable (URL, URL) -> Bool)?
	init(shouldRetainPremiumHeader: (@Sendable (URL, URL) -> Bool)? = nil) {
		self.shouldRetainPremiumHeader = shouldRetainPremiumHeader
	}
	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
		AuthRedirectPolicy.follow(task, response: response, request: request,
								  shouldRetainPremiumHeader: shouldRetainPremiumHeader) { safe in
			if safe?.value(forHTTPHeaderField: "ryukSignUUID") == nil { self.shouldRetainPremiumHeader = nil }
			completionHandler(safe)
		}
	}
}
