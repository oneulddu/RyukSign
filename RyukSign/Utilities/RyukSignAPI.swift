//
//  RyukSignAPI.swift
//  RyukSign
//
//  RyukSign configuration and constants
//

import Foundation
import UIKit
import Security
import NimbleJSON

enum RyukSignAPI {
	static let shopURL = URL(string: "https://ryuksign.com")!
	static let findKeyURL = URL(string: "https://dashboard.ryuksign.com/key")!
	static let manageURL = URL(string: "https://dashboard.ryuksign.com/premium")!

	static func normalizedKey(_ raw: String) -> String? {
		let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
		return key.range(of: #"^RYK-[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}$"#, options: .regularExpression) != nil ? key : nil
	}

	// MARK: - Contact

	static let telegramUsername = "@axryuk"
	static let telegramURL = URL(string: "https://t.me/axryuk")!
	static let contactSuffix = "Contact \(telegramUsername) on Telegram"

	// MARK: - API

	static let apiBaseURL = "https://ryuksign.com/api"
	static let apiValidateEndpoint = "\(apiBaseURL)/validate"
	static let apiURLsEndpoint = "\(apiBaseURL)/urls"
	static let apiHealthEndpoint = "\(apiBaseURL)/health"

	// MARK: - API Models

	struct URLsResponse: Decodable {
		struct Item: Decodable {
			let url: String
		}

		let urls: [Item]?
		let expiresAt: Int?
		enum CodingKeys: String, CodingKey {
			case urls
			case expiresAt = "expires_at"
		}
	}

	struct ErrorResponse: Decodable {
		private struct Problem: Decodable { let msg: String }

		let detail: String

		enum CodingKeys: CodingKey { case detail }

		init(from decoder: Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			detail = try (try? container.decode(String.self, forKey: .detail))
				?? container.decode([Problem].self, forKey: .detail).map(\.msg).joined(separator: "\n")
		}
	}

	// MARK: - Repos

	static let reposListURL = URL(string: "https://raw.githubusercontent.com/faroukbmiled/RyukSign/refs/heads/main/repos.json")!

	// MARK: - Device Identity

	static var deviceUUID: String? { IdentityVault.deviceUUID }

	// MARK: - Premium State

	static var isPremium: Bool {
		get { IdentityVault.read(.premiumActive) == "true" }
		set {
			if newValue {
				IdentityVault.write(.premiumActive, "true")
			} else {
				IdentityVault.delete(.premiumActive)
			}
		}
	}

	static func getSavedPremiumURLs() -> [URL]? {
		let urls = PremiumAuthority.roster
		return urls.isEmpty ? nil : urls
	}

	static func clearPremiumIdentity() throws {
		try PremiumAuthority.clear()
		try clearPremiumHints()
	}

	static func clearPremiumHints() throws {
		UserDefaults.standard.removeObject(forKey: premiumSourcesKey)
		SourceCache.discardLegacyEntries()
		// Cached URL variants cannot be reconstructed from the remaining source rows.
		URLCache.shared.removeAllCachedResponses()
		let activeDeleted = IdentityVault.delete(.premiumActive)
		let urlsDeleted = IdentityVault.delete(.premiumURLs)
		guard activeDeleted && urlsDeleted else { throw CocoaError(.fileWriteUnknown) }
	}

	static var hasStoredPremiumButNotLocal: Bool {
		(isPremium || legacyRecoveryHint || !PremiumAuthority.roster.isEmpty) && !PremiumAuthority.hasOrigins
	}

	// MARK: - Migration

	private static var legacyRecoveryHint: Bool {
		!(UserDefaults.standard.stringArray(forKey: premiumSourcesKey) ?? []).isEmpty || IdentityVault.read(.premiumURLs) != nil
	}

	static func migrateIfNeeded() {
		UserDefaults.standard.removeObject(forKey: "RyukSign.premiumAuthority.v1")
		guard legacyRecoveryHint else { return }
		isPremium = true
		UserDefaults.standard.removeObject(forKey: premiumSourcesKey)
		IdentityVault.delete(.premiumURLs)
	}

	// MARK: - Premium Sources

	private static let premiumSourcesKey = "RyukSign.premiumSourceHosts"

	static func isPremiumSource(_ url: URL) -> Bool {
		PremiumAuthority.contains(url)
	}

	static let authHeader = "ryukSignUUID"

	static func authHeaders(for url: URL) -> [String: String] {
		guard isPremiumSource(url) else { return [:] }
		var headers = ["Cache-Control": "no-store"]
		headers[authHeader] = deviceUUID
		return headers
	}

	@MainActor
	static func catalogURL(for url: URL) -> URL {
		guard isPremiumSource(url) else { return url }

		let items = PremiumFilterPreferences.shared.queryItems
		guard
			!items.isEmpty,
			var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
		else {
			return url
		}

		components.queryItems = (components.queryItems ?? []) + items
		return components.url ?? url
	}

	static func applyAuthHeaders(to request: inout URLRequest) {
		request.setValue(request.url.flatMap { authHeaders(for: $0)[authHeader] }, forHTTPHeaderField: authHeader)
	}

	// MARK: - Excluded Sources

	private static let excludedSourcesKey = SourcePreferenceKey.exclusions.rawValue

	/// Set of source identifiers excluded from "All Repositories"
	static var excludedSourceIdentifiers: Set<String> {
		get {
			let array = UserDefaults.standard.stringArray(forKey: excludedSourcesKey) ?? []
			return Set(array)
		}
		set {
			UserDefaults.standard.set(Array(newValue), forKey: excludedSourcesKey)
		}
	}

	static func isSourceExcluded(_ identifier: String) -> Bool {
		excludedSourceIdentifiers.contains(identifier)
	}

	static func setSourceExcluded(_ identifier: String, excluded: Bool) {
		var ids = excludedSourceIdentifiers
		if excluded {
			ids.insert(identifier)
		} else {
			ids.remove(identifier)
		}
		excludedSourceIdentifiers = ids
	}

	// MARK: - Helper Methods

	static func openTelegram() {
		UIApplication.shared.open(telegramURL)
	}

	static func errorMessage(_ message: String, includeContact: Bool = false) -> String {
		if includeContact {
			return "\(message)\n\n\(contactSuffix)"
		}
		return message
	}
}
