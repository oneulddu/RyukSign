import Foundation
import ImageIO

struct CatalogApp: Decodable {
	let trackId: Int64
	let bundleId: String
	let trackName, artistName, version, currentVersionReleaseDate, releaseDate: String?
	let minimumOsVersion, fileSizeBytes, releaseNotes, artworkUrl100: String?
}

enum CatalogEndpoint {
	case search(String), lookup(String)

	func url(country: String, limit: Int = 25) throws -> URL {
		var c = URLComponents()
		c.scheme = "https"
		c.host = "itunes.apple.com"
		let item: URLQueryItem
		switch self {
		case .search(let term):
			c.path = "/search"
			item = URLQueryItem(name: "term", value: term)
		case .lookup(let id):
			c.path = "/lookup"
			item = URLQueryItem(name: "bundleId", value: id)
		}
		c.queryItems = [item, URLQueryItem(name: "country", value: AppStoreCatalogService.storefront(country)),
		                URLQueryItem(name: "entity", value: "software"),
		                URLQueryItem(name: "limit", value: String(max(1, min(25, limit))))]
		// A form-style server interprets a literal plus as a space.
		c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
			.replacingOccurrences(of: "/", with: "%2F")
		guard let url = c.url else { throw URLError(.badURL) }
		return url
	}
}

enum CatalogResource {
	case catalog, artwork

	var byteLimit: Int { self == .catalog ? 2 * 1024 * 1024 : 1024 * 1024 }

	func allows(_ url: URL) -> Bool {
		guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
		      c.scheme == "https", c.user == nil, c.password == nil, c.fragment == nil,
		      c.port == nil || c.port == 443, let host = c.percentEncodedHost else { return false }
		switch self {
		case .catalog:
			return host == "itunes.apple.com" && ["/search", "/lookup"].contains(c.percentEncodedPath)
		case .artwork:
			return (1...5).contains { host == "is\($0)-ssl.mzstatic.com" }
		}
	}
}

enum CatalogFailure: Error, Equatable {
	case status(Int), oversized
}

final class CatalogTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
	private let resource: CatalogResource
	private let finish: @Sendable (Result<Data, Error>) -> Void
	private var body = Data()
	private var failure: Error?

	init(resource: CatalogResource, finish: @escaping @Sendable (Result<Data, Error>) -> Void) {
		self.resource = resource
		self.finish = finish
	}

	static func load(_ url: URL, as resource: CatalogResource) async throws -> Data {
		guard resource.allows(url) else { throw URLError(.unsupportedURL) }
		let config = URLSessionConfiguration.ephemeral
		config.urlCache = nil
		config.httpCookieStorage = nil
		config.httpShouldSetCookies = false
		config.httpAdditionalHeaders = nil
		config.urlCredentialStorage = nil
		let stream = AsyncThrowingStream<Data, Error> { continuation in
			let delegate = CatalogTransfer(resource: resource) { result in
				switch result {
				case .success(let data):
					continuation.yield(data)
					continuation.finish()
				case .failure(let error):
					continuation.finish(throwing: error)
				}
			}
			let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
			var request = URLRequest(url: url)
			request.httpMethod = "GET"
			let task = session.dataTask(with: request)
			continuation.onTermination = { @Sendable reason in
				if case .cancelled = reason { task.cancel() }
			}
			task.resume()
			session.finishTasksAndInvalidate()
		}
		for try await data in stream { try Task.checkCancellation(); return data }
		throw CancellationError()
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
	                newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
		completionHandler(nil)
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
	                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
		urlSession(session, didReceive: challenge, completionHandler: completionHandler)
	}

	func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
	                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
		completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
		                  ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
	}

	func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
	                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
		guard let http = response as? HTTPURLResponse, let url = http.url, resource.allows(url) else {
			failure = URLError(.badServerResponse)
			return completionHandler(.cancel)
		}
		guard http.statusCode == 200 else {
			failure = CatalogFailure.status(http.statusCode)
			return completionHandler(.cancel)
		}
		completionHandler(.allow)
	}

	func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
		guard failure == nil else { return }
		guard data.count <= resource.byteLimit - body.count else {
			failure = CatalogFailure.oversized
			dataTask.cancel()
			return
		}
		body.append(data)
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		if let error = failure ?? error { finish(.failure(error)) }
		else { finish(.success(body)) }
	}
}

struct CatalogGeneration {
	private var current = UUID()
	mutating func advance() -> UUID { current = UUID(); return current }
	func accepts(_ token: UUID) -> Bool { current == token }
}

enum AppStoreCatalogService {
	static func storefront(_ region: String? = Locale.current.region?.identifier) -> String {
		guard let region, region.utf8.count == 2,
		      region.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return "kr" }
		return region.lowercased()
	}

	static func matches(_ id: String, identifier: String?, originalIdentifier: String?) -> Bool {
		!id.isEmpty && (identifier == id || originalIdentifier == id)
	}

	static func apps(_ endpoint: CatalogEndpoint, country: String) async throws -> [CatalogApp] {
		struct Response: Decodable { let results: [CatalogApp] }
		let data = try await CatalogTransfer.load(endpoint.url(country: country), as: .catalog)
		return try JSONDecoder().decode(Response.self, from: data).results.filter { $0.trackId > 0 && !$0.bundleId.isEmpty }
	}

	static func artwork(_ url: URL) async throws -> CGImage {
		let data = try await CatalogTransfer.load(url, as: .artwork)
		let options = [kCGImageSourceShouldCache: false] as CFDictionary
		guard let source = CGImageSourceCreateWithData(data as CFData, options),
		      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
		      let width = properties[kCGImagePropertyPixelWidth] as? Int,
		      let height = properties[kCGImagePropertyPixelHeight] as? Int,
		      (1...2048).contains(width), (1...2048).contains(height),
		      let image = CGImageSourceCreateImageAtIndex(source, 0, options) else { throw URLError(.cannotDecodeContentData) }
		return image
	}
}
