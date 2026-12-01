import Foundation
import NimbleJSON

@MainActor final class GitHubAccountStatus: ObservableObject {
	struct Quota: Equatable {
		let limit: Int
		let remaining: Int
		let reset: Date
	}

	enum State: Equatable {
		case notConfigured(Quota?)
		case checking
		case connected(login: String, quota: Quota)
		case rateLimited(reset: Date?)
		case denied
		case failed(String)
	}

	@Published private(set) var state: State = .checking
	private var load: UUID?

	private struct User: Decodable { let login: String }
	private struct RateLimit: Decodable {
		struct Resources: Decodable { let core: Rate }
		struct Rate: Decodable { let limit: Int; let remaining: Int; let reset: TimeInterval }
		let resources: Resources
	}

	private static let userURL = RepositoryPath.url(host: "api.github.com", components: ["user"])
	private static let rateLimitURL = RepositoryPath.url(host: "api.github.com", components: ["rate_limit"])

	/// Clears the shown account and quota before awaiting, so a changed token never shows the previous one's data.
	func refresh() async {
		let current = UUID()
		load = current
		let generation = RepositoryProvider.generation
		state = .checking
		var authenticated = false
		do {
			let rateRequests = try Self.tokenOnly(RepositoryProvider.requests(for: Self.rateLimitURL))
			authenticated = rateRequests.primary.isAuthenticated
			let rate = try await GitHubClient.get(RateLimit.self, requests: rateRequests).value.resources.core
			let quota = Quota(limit: rate.limit, remaining: rate.remaining, reset: Date(timeIntervalSince1970: rate.reset))
			guard isCurrent(current, generation) else { return }
			if quota.remaining == 0 {
				state = .rateLimited(reset: quota.reset)
				return
			}
			guard authenticated else {
				state = .notConfigured(quota)
				return
			}
			let userRequests = try Self.tokenOnly(RepositoryProvider.requests(for: Self.userURL))
			let user = try await GitHubClient.get(User.self, requests: userRequests).value
			guard isCurrent(current, generation) else { return }
			state = .connected(login: user.login, quota: quota)
		} catch {
			guard isCurrent(current, generation) else { return }
			state = Self.classify(error, authenticated: authenticated)
		}
	}

	private func isCurrent(_ current: UUID, _ generation: UUID) -> Bool {
		load == current && RepositoryProvider.generation == generation
	}

	/// The anonymous fallback would report the shared anonymous quota as the token's.
	private static func tokenOnly(_ requests: RepositoryRequests) -> RepositoryRequests {
		RepositoryRequests(primary: requests.primary, generation: requests.generation)
	}

	private static func classify(_ error: Error, authenticated: Bool) -> State {
		let cause = (error as? RepositoryRequests.Failure)?.cause ?? error
		if let http = cause as? NBHTTPFailure {
			if http.rateLimited { return .rateLimited(reset: nil) }
			if authenticated && http.deniesAccess { return .denied }
		}
		return .failed((error as? LocalizedError)?.errorDescription ?? .localized("Could not check GitHub status."))
	}
}
