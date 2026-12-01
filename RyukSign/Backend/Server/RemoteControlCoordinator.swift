import Foundation
import Combine
import ZIPFoundation

struct RemoteFailure: Error {
	let status: Int
	init(_ status: Int) { self.status = status }
}

struct RemoteReservedPorts {
	static let preference = "RyukSign.remotePort"
	static let defaultPort = 8420
	let configured: Int
	let active: Int?

	func validate(webManagerPort: Int) throws {
		guard webManagerPort != configured, webManagerPort != active else {
			throw NSError(domain: "RyukSign.RemoteControl", code: 409, userInfo: [
				NSLocalizedDescriptionKey: NSLocalizedString("Choose a port not reserved for Remote CLI.", comment: "")
			])
		}
	}
}

@MainActor final class RemoteControlCoordinator: ObservableObject {
	var reservedPorts: RemoteReservedPorts {
		.init(configured: UserDefaults.standard.object(forKey: RemoteReservedPorts.preference) as? Int ?? RemoteReservedPorts.defaultPort, active: port)
	}
	private static let lifetime: TimeInterval = 120
	private static let pendingLimit = 5
	struct Prompt: Equatable, Identifiable {
		let id: UUID
		let clientName: String
		let scope: RemoteScope
		let approvalCode: String
		let secretHash: Data
	}
	private struct Pair {
		let prompt: Prompt
		let deadline: TimeInterval
		var approved = false
	}
	@Published private(set) var prompt: Prompt?
	@Published private(set) var port: Int?
	private var server: RemoteControlServer?
	private var pairs: [Pair] = []
	private var recentRequests: [TimeInterval] = []
	private var expiry: Task<Void, Never>?
	let auth: RemoteControlAuthStore
	let library: RemoteControlLibrary
	private let uploadDirectory: URL
	let availableBytes: (URL) -> Int64?
	private let now: () -> TimeInterval

	init(auth: RemoteControlAuthStore, library: RemoteControlLibrary,
		 uploadDirectory: URL = FileManager.default.temporaryDirectory,
		 availableBytes: @escaping (URL) -> Int64? = ArchiveImportPolicy.availableBytes,
		 now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
		self.auth = auth
		self.library = library
		self.uploadDirectory = uploadDirectory
		self.availableBytes = availableBytes
		self.now = now
		auth.didRevoke = { [weak self] id in self?.server?.revokeUpload(clientID: id) }
	}

	func start(port: Int, reservedPort: Int) throws {
		stop()
		guard (1024...65535).contains(port), port != reservedPort else { throw RemoteFailure(400) }
		try listen(on: port)
	}

	func listen(on port: Int) throws {
		precondition(server == nil)
		try auth.refresh()
		let server = RemoteControlServer(owner: self, uploadDirectory: uploadDirectory)
		let bound = try server.start(port: port)
		self.server = server
		self.port = bound
	}

	func stop() {
		port = nil
		let old = server
		server = nil
		pairs.removeAll()
		recentRequests.removeAll()
		expiry?.cancel()
		prompt = nil
		old?.stop()
	}

	func accepts(_ listener: RemoteControlServer) -> Bool { server === listener }

	private func prune() {
		let time = now()
		pairs.removeAll { $0.deadline <= time }
		prompt = pairs.first { !$0.approved }?.prompt
		expiry?.cancel()
		if let deadline = pairs.first?.deadline {
			expiry = Task { [weak self] in
				do { try await Task.sleep(nanoseconds: UInt64((deadline - time) * 1e9)) } catch { return }
				self?.prune()
			}
		}
	}

	func request(name: String, scope: RemoteScope) throws -> [String: Any] {
		prune()
		let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._-"))
		let clean = String(String.UnicodeScalarView(name.unicodeScalars.filter(allowed.contains).prefix(48))).trimmingCharacters(in: .whitespaces)
		guard !clean.isEmpty else { throw RemoteFailure(400) }
		let time = now()
		recentRequests.removeAll { $0 + Self.lifetime <= time }
		guard pairs.count < Self.pendingLimit, recentRequests.count < Self.pendingLimit else { throw RemoteFailure(429) }
		let secret = try RemoteSecret.generate()
		let request = Prompt(id: UUID(), clientName: clean, scope: scope, approvalCode: String(format: "%06d", Int.random(in: 0..<1_000_000)), secretHash: RemoteSecret.digest(secret))
		pairs.append(Pair(prompt: request, deadline: time + Self.lifetime))
		recentRequests.append(time)
		prune()
		return ["pairingId": request.id.uuidString, "approvalCode": request.approvalCode,
				"expiresAt": Date().addingTimeInterval(Self.lifetime).formatted(.iso8601), "redemptionSecret": secret]
	}

	func decide(_ shown: Prompt, approve: Bool) {
		prune()
		guard shown == prompt, let i = pairs.firstIndex(where: { $0.prompt == shown }) else { return }
		if approve { pairs[i].approved = true } else { pairs.remove(at: i) }
		prune()
	}

	func redeem(id: UUID, secret: String) throws -> String {
		prune()
		guard let i = pairs.firstIndex(where: { $0.prompt.id == id }), pairs[i].approved,
			  RemoteSecret.matches(pairs[i].prompt.secretHash, RemoteSecret.digest(secret)) else { throw RemoteFailure(403) }
		let approved = pairs.remove(at: i).prompt
		prune()
		return try auth.mint(name: approved.clientName, scope: approved.scope)
	}
}
