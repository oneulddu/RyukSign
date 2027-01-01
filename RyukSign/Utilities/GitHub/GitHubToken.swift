//
//  GitHubToken.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import NimbleJSON

extension GitHubToken {
	enum Failure: LocalizedError {
		case rejected, unreachable

		var errorDescription: String? {
			switch self {
			case .rejected: .localized("GitHub doesn't accept this token. It may be expired.")
			case .unreachable: .localized("Couldn't reach GitHub. Try again later.")
			}
		}
	}

	struct Account {
		let name: String
		let expiration: Date?
	}

	static let createURL = URL(string: "https://github.com/settings/personal-access-tokens/new?name=RyukSign&description=Private+repositories+and+nightly+builds&expires_in=365&contents=read&actions=read")!

	func account() async throws -> Account {
		struct User: Decodable { let login: String }
		try RepositoryProvider.validateToken(value)
		let url = RepositoryPath.url(host: "api.github.com", components: ["user"])
		var requests = try RepositoryProvider.requests(for: url) { _ in value }
		requests.fallbacks = []
		var expiration: Date?
		do {
			let result = try await requests.fetch(User.self, onResponse: { response in
				expiration = response.value(forHTTPHeaderField: "github-authentication-token-expiration")
					.flatMap { try? Date($0.prefix(10), strategy: .iso8601.year().month().day()) }
			})
			return Account(name: result.value.login, expiration: expiration)
		} catch let failure as RepositoryRequests.Failure {
			if (failure.cause as? NBHTTPFailure)?.deniesAccess == true { throw Failure.rejected }
			throw Failure.unreachable
		}
	}
}
