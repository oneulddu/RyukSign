import Foundation
import Security
import CryptoKit
import Combine

enum RemoteScope: String, Codable {
	case read, sign, admin
}

enum RemoteSecret {
	static func generate() throws -> String {
		var bytes = [UInt8](repeating: 0, count: 32)
		let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
		guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
		return bytes.map { String(format: "%02x", $0) }.joined()
	}

	static func digest(_ value: String) -> Data { Data(SHA256.hash(data: Data(value.utf8))) }

	static func matches(_ lhs: Data, _ rhs: Data) -> Bool {
		guard lhs.count == rhs.count else { return false }
		var difference: UInt8 = 0
		for (a, b) in zip(lhs, rhs) { difference |= a ^ b }
		return difference == 0
	}
}

protocol RemoteCredentialStorage {
	func read() throws -> Data?
	func write(_ bytes: Data) throws
}

struct RemoteKeychain: RemoteCredentialStorage {
	private let query: [String: Any] = [
		kSecClass as String: kSecClassGenericPassword,
		kSecAttrService as String: "RyukSign.remote-control",
		kSecAttrAccount as String: "clients",
		kSecAttrSynchronizable as String: false
	]

	func read() throws -> Data? {
		var item: CFTypeRef?
		let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { _, v in v } as CFDictionary, &item)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess, let data = item as? Data else {
			throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
		}
		return data
	}

	func write(_ bytes: Data) throws {
		let fields: [String: Any] = [kSecValueData as String: bytes, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
		var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
		if status == errSecItemNotFound {
			status = SecItemAdd(query.merging(fields) { _, v in v } as CFDictionary, nil)
		}
		guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
	}
}

@MainActor final class RemoteControlAuthStore: ObservableObject {
	struct Client: Codable, Identifiable {
		let id: UUID
		let clientName: String
		let scope: RemoteScope
		let createdAt: Date
		var lastUsedAt: Date?
		fileprivate let digest: Data
	}
	private let storage: RemoteCredentialStorage
	var didRevoke: ((UUID?) -> Void)?
	@Published private(set) var clients: [Client] = []

	init(storage: RemoteCredentialStorage = RemoteKeychain()) { self.storage = storage }

	private func storedClients() throws -> [Client] {
		try storage.read().map { try JSONDecoder().decode([Client].self, from: $0) } ?? []
	}

	func refresh() throws {
		let lastUsed = Dictionary(uniqueKeysWithValues: clients.compactMap { client in client.lastUsedAt.map { (client.id, $0) } })
		clients = try storedClients().map { record in
			var client = record
			if let date = lastUsed[client.id] { client.lastUsedAt = date }
			return client
		}
	}

	private func save(_ records: [Client]) throws {
		try storage.write(JSONEncoder().encode(records))
		clients = records
	}

	func mint(name: String, scope: RemoteScope) throws -> String {
		try refresh()
		let token = try RemoteSecret.generate()
		try save(clients + [Client(id: UUID(), clientName: name, scope: scope, createdAt: Date(), digest: RemoteSecret.digest(token))])
		return token
	}

	func verify(token: String) throws -> Client? {
		let hash = RemoteSecret.digest(token)
		return try storedClients().first { RemoteSecret.matches($0.digest, hash) }
	}

	func touchLastUsed(clientID: UUID) {
		if let i = clients.firstIndex(where: { $0.id == clientID }) { clients[i].lastUsedAt = Date() }
	}

	func revoke(_ id: UUID?) throws {
		try refresh()
		try save(clients.filter { id != nil && $0.id != id })
		didRevoke?(id)
	}
}
