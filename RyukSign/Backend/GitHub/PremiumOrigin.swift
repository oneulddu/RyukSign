import Foundation
import Security

struct PremiumOrigin: Hashable {
	let key: String
	init?(_ url: URL) {
		guard let host = Self.canonicalHost(url) else { return nil }
		let key = "https://\(host):443"
		guard let parsed = URL(string: key), Self.canonicalHost(parsed) == host else { return nil }
		self.key = key
	}

	private static func canonicalHost(_ url: URL) -> String? {
		guard url.baseURL == nil, !SourceURLPolicy.unsafe(url), let parts = SourceURLPolicy.endpointComponents(url),
			  parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil else { return nil }
		return parts.encodedHost
	}

	static func eligibleCatalog(_ url: URL) -> Bool { Self(url) != nil }
}

protocol PremiumRegistryStorage {
	func read() throws -> Data?
	func write(_ data: Data) throws
	func delete() throws
}

struct PremiumRegistryKeychain: PremiumRegistryStorage {
	private let query: [String: Any] = [
		kSecClass as String: kSecClassGenericPassword,
		kSecAttrService as String: PremiumAuthority.key,
		kSecAttrAccount as String: "registry.v2",
		kSecAttrSynchronizable as String: false
	]
	func read() throws -> Data? {
		var item: CFTypeRef?
		var lookup = query
		lookup[kSecReturnData as String] = true
		let status = SecItemCopyMatching(lookup as CFDictionary, &item)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
		guard let bytes = item as? Data else { throw CocoaError(.fileReadCorruptFile) }
		return bytes
	}
	func write(_ data: Data) throws {
		let fields: [String: Any] = [kSecValueData as String: data,
			kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
		var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
		if status == errSecItemNotFound {
			status = SecItemAdd(query.merging(fields) { _, v in v } as CFDictionary, nil)
		}
		guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
	}
	func delete() throws {
		let status = SecItemDelete(query as CFDictionary)
		guard status == errSecSuccess || status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
	}
}

enum SourceProvenance: String { case ordinary, verifiedCatalog }

enum CredentialEpoch {
	private static let lock = NSLock()
	private static var file: URL { PremiumAuthority.installationFile.deletingLastPathComponent().appendingPathComponent("credential-epoch") }
	static func read() throws -> UInt64 {
		do { return try JSONDecoder().decode(UInt64.self, from: Data(contentsOf: file)) }
		catch let error as CocoaError where error.code == .fileReadNoSuchFile { return 0 }
	}
	static func advance() throws {
		try lock.withLock {
			let current = try read()
			guard current < UInt64.max else { throw CocoaError(.fileWriteUnknown) }
			var directory = file.deletingLastPathComponent()
			try Foundation.FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
			var excluded = URLResourceValues()
			excluded.isExcludedFromBackup = true
			try directory.setResourceValues(excluded)
			try JSONEncoder().encode(current + 1).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
		}
	}
}

enum PremiumAuthority {
	static let didChange = Notification.Name("RyukSign.premiumAuthorityChanged")
	static let key = "RyukSign.premiumAuthority.v2"
	private static let lock = NSRecursiveLock()
	private static var revision: UInt64 = 0
	static var generation: UInt64 { lock.withLock { revision } }
	static var storage: PremiumRegistryStorage = PremiumRegistryKeychain()
	static var installationFile = URL.applicationSupportDirectory
		.appendingPathComponent("PremiumInstallation", isDirectory: true).appendingPathComponent("id")
	struct Rows: Codable {
		let transactionID: UUID?
		let witnesses: Set<String>
	}
	struct Snapshot: Codable {
		let transactionID: UUID
		let origins: [String]
		let roster: [URL]
	}
	private struct Envelope: Codable {
		let schemaVersion: Int
		let installationID: UUID
		let snapshots: [Snapshot]
	}
	enum Change {
		case activate([URL], generation: UInt64, operationToken: UUID)
		case remove, reset
	}
	enum AttemptKind: Equatable {
		case normal(origin: PremiumOrigin, generation: UInt64)
		case verifiedActivation(origin: PremiumOrigin, generation: UInt64, operationToken: UUID)

		func retains(_ from: URL, _ to: URL) -> Bool {
			guard let source = PremiumOrigin(from), let target = PremiumOrigin(to), source == target else { return false }
			switch self {
			case let .normal(origin, generation):
				return origin == target && PremiumAuthority.effective(generation)?.origins.contains(origin.key) == true
			case let .verifiedActivation(origin, generation, token):
				return origin == target && lock.withLock { current(token, generation, origin) }
			}
		}
	}
	private static var operation: (token: UUID, installationID: UUID, origins: Set<PremiumOrigin>)?

	private static func installationID(create: Bool) throws -> UUID? {
		do {
			return try JSONDecoder().decode(UUID.self, from: Data(contentsOf: installationFile))
		} catch is DecodingError {
			guard create else { return nil }
		} catch let error as CocoaError where error.code == .fileReadNoSuchFile {
			guard create else { return nil }
		}
		var directory = installationFile.deletingLastPathComponent()
		try Foundation.FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		var excluded = URLResourceValues()
		excluded.isExcludedFromBackup = true
		try directory.setResourceValues(excluded)
		let id = UUID()
		try JSONEncoder().encode(id).write(to: installationFile, options: .atomic)
		try installationFile.setResourceValues(excluded)
		return id
	}

	private static func selected(_ rows: Rows, _ id: UUID) throws -> Snapshot? {
		guard let selector = rows.transactionID, let data = try storage.read(),
			  let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
			  envelope.schemaVersion == 2, envelope.installationID == id, (1...2).contains(envelope.snapshots.count),
			  Set(envelope.snapshots.map(\.transactionID)).count == envelope.snapshots.count,
			  envelope.snapshots.allSatisfy({ snapshot in
				  snapshot.roster.allSatisfy(PremiumOrigin.eligibleCatalog) &&
				  snapshot.origins.allSatisfy { key in URL(string: key).flatMap(PremiumOrigin.init)?.key == key }
			  }) else { return nil }
		return envelope.snapshots.first { $0.transactionID == selector }
	}

	private static func effective(_ expected: UInt64) -> Snapshot? {
		guard let rows = try? Storage.shared.committedAuthorityRows() else { return nil }
		return lock.withLock {
			guard revision == expected, let id = try? installationID(create: false),
				  let snapshot = try? selected(rows, id) else { return nil }
			return Snapshot(transactionID: snapshot.transactionID, origins: snapshot.origins.filter(rows.witnesses.contains), roster: snapshot.roster)
		}
	}
	static var hasOrigins: Bool { effective(generation)?.origins.isEmpty == false }
	static var roster: [URL] { effective(generation)?.roster ?? [] }
	static func normal(_ url: URL) -> AttemptKind? {
		let expected = generation
		guard let origin = PremiumOrigin(url), effective(expected)?.origins.contains(origin.key) == true else { return nil }
		return .normal(origin: origin, generation: expected)
	}
	static func contains(_ url: URL) -> Bool {
		normal(url) != nil
	}

	static func beginActivation(_ urls: [URL], generation: UInt64, fromSelectedRoster: Bool = false) throws -> UUID {
		let rows = try Storage.shared.committedAuthorityRows()
		return try lock.withLock {
			guard revision == generation, let id = try installationID(create: !fromSelectedRoster) else { throw URLError(.userCancelledAuthentication) }
			if fromSelectedRoster, try selected(rows, id)?.roster != urls { throw URLError(.userCancelledAuthentication) }
			let token = UUID()
			operation = (token, id, Set(urls.compactMap(PremiumOrigin.init)))
			return token
		}
	}
	static func endActivation(_ token: UUID) {
		lock.withLock { if operation?.token == token { operation = nil } }
	}
	private static func current(_ token: UUID, _ generation: UInt64, _ origin: PremiumOrigin) -> Bool {
		guard let operation, operation.token == token, revision == generation, operation.origins.contains(origin),
			  let id = try? installationID(create: false) else { return false }
		return id == operation.installationID
	}
	private static func prepare(_ change: Change, before: Rows, transactionID: UUID, witnesses: Set<String>) throws {
		guard let id = try installationID(create: false) else {
			if case .activate = change { throw URLError(.userCancelledAuthentication) }
			return try storage.delete()
		}
		let old = try selected(before, id)
		var origins = Set(old?.origins ?? []).intersection(before.witnesses)
		var roster = old?.roster ?? []
		switch change {
		case let .activate(urls, expected, token):
			guard !urls.isEmpty, urls.allSatisfy({ url in
				guard let origin = PremiumOrigin(url) else { return false }
				return current(token, expected, origin) && witnesses.contains(origin.key)
			}) else { throw URLError(.userCancelledAuthentication) }
			origins.formUnion(urls.compactMap { PremiumOrigin($0)?.key })
			roster = urls
		case .remove: break
		case .reset: origins.removeAll(); roster.removeAll()
		}
		let next = Snapshot(transactionID: transactionID, origins: origins.intersection(witnesses).sorted(), roster: roster)
		let slots = [old, next].compactMap { $0 }
		try storage.write(JSONEncoder().encode(Envelope(schemaVersion: 2, installationID: id, snapshots: slots)))
	}
	static func commit(_ change: Change, before: Rows, transactionID: UUID, witnesses: Set<String>, save: () throws -> Void) throws {
		try lock.withLock {
			try CredentialEpoch.advance()
			try prepare(change, before: before, transactionID: transactionID, witnesses: witnesses)
			try save()
			revision += 1
			operation = nil
		}
		notify()
	}
	private static func notify() {
		let post = { NotificationCenter.default.post(name: didChange, object: nil) }
		if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
	}
	static func clear() throws {
		try lock.withLock { try CredentialEpoch.advance(); try storage.delete(); operation = nil; revision += 1 }
		notify()
	}
}
