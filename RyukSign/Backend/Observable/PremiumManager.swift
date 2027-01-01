//
//  PremiumManager.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import AltSourceKit
import NimbleJSON
import OSLog

@MainActor
final class PremiumManager: ObservableObject {
	static let shared = PremiumManager()

	enum PremiumError: LocalizedError {
		case noDeviceID
		case notActivated
		case unavailable
		case empty
		case invalidKey
		case access(String)
		case message(String)

		var isKeyIssue: Bool {
			switch self {
			case .notActivated, .invalidKey, .access: return true
			default: return false
			}
		}

		var errorDescription: String? {
			switch self {
			case .noDeviceID: return .localized("Unable to retrieve device identifier. Please try again.")
			case .notActivated: return .localized("No premium access is registered for this device ID.")
			case .unavailable: return .localized("Device recovery isn't available on the server yet.")
			case .empty: return .localized("Failed to fetch repository data from the provided URLs.")
			case .invalidKey: return .localized("Invalid key format. Keys should be in format: RYK-XXXX-XXXX-XXXX")
			case .access(let message), .message(let message): return message
			}
		}
	}

	@Published private(set) var isWorking = false
	var isActive: Bool { PremiumAuthority.hasOrigins }
	@Published private(set) var sourceCount = 0
	@Published private(set) var expiresAt: Int?
	var endDate: Date? {
		guard let expiresAt, expiresAt > 0 else { return nil }
		return Date(timeIntervalSince1970: TimeInterval(expiresAt))
	}
	var daysLeft: Int? {
		endDate.map { max(0, Calendar.current.dateComponents([.day], from: .now, to: $0).day ?? 0) }
	}
	var isEndingSoon: Bool { isActive && (daysLeft ?? .max) <= 14 }
	var termText: String? {
		guard isActive else { return nil }
		if expiresAt == 0 { return .localized("Premium · never ends") }
		return endDate.map { .localized("Premium until %@", arguments: $0.formatted(date: .abbreviated, time: .omitted)) }
	}

	private init() {
		refresh()
		NotificationCenter.default.addObserver(forName: PremiumAuthority.didChange, object: nil, queue: .main) { [weak self] _ in
			Task { @MainActor in self?.refresh() }
		}
	}

	func refresh() {
		if !isActive { expiresAt = nil }
		sourceCount = Storage.shared.getSources().filter { source in
			source.sourceURL.map { RyukSignAPI.isPremiumSource($0) } ?? false
		}.count
		SourceCollections.shared.refreshCuration()
	}

	func redeem(key: String) async throws -> Int {
		guard let endpoint = URL(string: RyukSignAPI.apiValidateEndpoint) else {
			throw PremiumError.message("Internal error: Invalid API URL configuration.")
		}

		guard let deviceUUID = RyukSignAPI.deviceUUID else { throw PremiumError.noDeviceID }

		guard let body = try? JSONSerialization.data(withJSONObject: ["device_uuid": deviceUUID]) else {
			throw PremiumError.message("Internal error: Failed to prepare request.")
		}

		var request = URLRequest(url: endpoint)
		request.httpMethod = "POST"
		request.setValue(key, forHTTPHeaderField: "X-API-Key")
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.httpBody = body

		isWorking = true
		defer { isWorking = false }

		let generation = PremiumAuthority.generation
		let urls = try await _requestURLs(request, missingAccess: .localized("Invalid API key. The key does not exist or has already been used."))
		return try await _activate(with: urls, generation: generation)
	}

	func restore() async throws -> Int {
		isWorking = true
		defer { isWorking = false }

		let generation = PremiumAuthority.generation
		guard let urls = RyukSignAPI.getSavedPremiumURLs() else {
			return try await _recover()
		}

		return try await _activate(with: urls, generation: generation, fromSelectedRoster: true)
	}

	func recoverFromServer() async throws -> Int {
		isWorking = true
		defer { isWorking = false }

		return try await _recover()
	}

	func reset() throws {
		try Storage.shared.resetSources(verifiedOnly: true)
		try RyukSignAPI.clearPremiumHints()
		refresh()
	}

	func refreshTerm() async {
		guard isActive, !isWorking else { return }
		_ = try? await _requestURLs(_urlsRequest(), missingAccess: "")
	}

	private func _urlsRequest() throws -> URLRequest {
		guard let uuid = RyukSignAPI.deviceUUID else { throw PremiumError.noDeviceID }
		guard let endpoint = URL(string: RyukSignAPI.apiURLsEndpoint) else { throw PremiumError.unavailable }

		var request = URLRequest(url: endpoint)
		request.setValue(uuid, forHTTPHeaderField: RyukSignAPI.authHeader)
		return request
	}

	private func _recover() async throws -> Int {
		let request = try _urlsRequest()
		let generation = PremiumAuthority.generation
		let urls = try await _requestURLs(request, missingAccess: PremiumError.notActivated.localizedDescription)
		return try await _activate(with: urls, generation: generation)
	}

	private func _requestURLs(_ request: URLRequest, missingAccess: String) async throws -> [URL] {
		var request = request
		request.timeoutInterval = 30

		let data: Data
		let response: URLResponse

		do {
			(data, response) = try await NBFetchService.uncachedData(for: request, delegate: PremiumAPIConnection())
		} catch let error as URLError {
			Logger.misc.error("Premium API network error: \(error.localizedDescription, privacy: .public)")

			switch error.code {
			case .notConnectedToInternet:
				throw PremiumError.message("No internet connection. Please check your network and try again.")
			case .timedOut:
				throw PremiumError.message("Request timed out. Please check your connection and try again.")
			case .cannotFindHost, .cannotConnectToHost:
				throw PremiumError.message("Cannot connect to RyukSign server. Please try again later.")
			default:
				throw PremiumError.message("Network error: \(error.localizedDescription)")
			}
		}

		guard let http = response as? HTTPURLResponse, http.url == request.url else {
			throw PremiumError.message("Unexpected response from server. Please try again.")
		}

		let detail = try? JSONDecoder().decode(RyukSignAPI.ErrorResponse.self, from: data).detail

		switch http.statusCode {
		case 200:
			expiresAt = try? JSONDecoder().decode(RyukSignAPI.URLsResponse.self, from: data).expiresAt
		case 401:
			throw PremiumError.access(detail ?? missingAccess)
		case 403:
			throw PremiumError.access(detail ?? .localized("This API key has been disabled."))
		case 404, 405, 501:
			throw PremiumError.unavailable
		case 422:
			throw PremiumError.message(detail ?? "Request validation failed.")
		case 500...599:
			throw PremiumError.message("RyukSign server is currently unavailable (Error \(http.statusCode)). Please try again later.")
		default:
			throw PremiumError.message("Unexpected error (HTTP \(http.statusCode)).")
		}

		let decoded = try? JSONDecoder().decode(RyukSignAPI.URLsResponse.self, from: data)
		let urls = (decoded?.urls ?? []).compactMap { URL(string: $0.url) }
		guard !urls.isEmpty else { throw PremiumError.message("Key validated but no repositories were returned.") }

		return urls
	}

	private func _activate(with urls: [URL], generation: UInt64, fromSelectedRoster: Bool = false) async throws -> Int {
		guard generation == PremiumAuthority.generation else { throw URLError(.userCancelledAuthentication) }
		let safeURLs = urls.filter(PremiumOrigin.eligibleCatalog)
		guard !safeURLs.isEmpty else { throw PremiumError.empty }
		guard let uuid = RyukSignAPI.deviceUUID else { throw PremiumError.noDeviceID }
		var repos = [URL: ASRepository]()
		let token = try PremiumAuthority.beginActivation(safeURLs, generation: generation, fromSelectedRoster: fromSelectedRoster)
		defer { PremiumAuthority.endActivation(token) }
		for url in safeURLs where repos[url] == nil {
			let kind = PremiumAuthority.AttemptKind.verifiedActivation(origin: PremiumOrigin(url)!, generation: generation, operationToken: token)
			let attempt = try RepositoryAttempt(url, access: .premium(uuid, kind),
												headers: ["ryukSignUUID": uuid], cacheable: false)
			repos[url] = try await RepositoryRequests(primary: attempt).fetch(ASRepository.self).value
			guard kind.retains(url, url) else { throw URLError(.userCancelledAuthentication) }
		}
		try Storage.shared.activateSources(repos, catalogs: safeURLs, generation: generation, operationToken: token)
		RyukSignAPI.isPremium = true

		refresh()
		return repos.count
	}
}

final class PremiumAPIConnection: NSObject, URLSessionTaskDelegate {
	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
