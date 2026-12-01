//
//  IdentityVault.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import Security

enum IdentityVault {
	enum Hint: String {
		case premiumActive
		case premiumURLs
	}
	private static let lock = NSLock()
	private static let identity = "deviceUUID"
	private static var pending: (value: String, recovered: Bool)?

	static var deviceUUID: String? {
		lock.withLock {
			do {
				if let existing = try lookup(identity) {
					return confirm(existing)
				}
				let contents = try fileContents()
				let recovery = contents[identity] ?? defaults(identity)
				let candidate: String
				if let recovery {
					guard usable(recovery) else { return nil }
					candidate = recovery
				} else {
					candidate = pending.flatMap { $0.recovered ? nil : $0.value } ?? UUID().uuidString
				}
				try CredentialEpoch.advance()
				pending = (candidate, recovery != nil)
				let status = add(identity, candidate)
				if status == errSecSuccess { return confirm(candidate) }
				if status == errSecDuplicateItem, let winner = try lookup(identity) {
					return confirm(winner)
				}
				return nil
			} catch { return nil }
		}
	}
	private static func confirm(_ value: String) -> String? {
		let contents = try? fileContents()
		if let stored = contents?[identity], usable(stored), stored != value { return nil }
		pending = nil
		if let contents, contents[identity] != value { try? mirror(identity, value, contents) }
		UserDefaults.standard.set(value, forKey: defaultsKey(identity))
		return value
	}
	static func read(_ hint: Hint) -> String? {
		lock.withLock {
			let key = hint.rawValue
			return (try? lookup(key)) ?? (try? fileContents()[key]) ?? defaults(key)
		}
	}
	static func write(_ hint: Hint, _ value: String) {
		lock.withLock {
			let key = hint.rawValue
			if SecItemUpdate(query(key) as CFDictionary, [kSecValueData:Data(value.utf8)] as CFDictionary) == errSecItemNotFound {
				_ = add(key, value)
			}
			if let contents = try? fileContents() { try? mirror(key, value, contents) }
			UserDefaults.standard.set(value, forKey: defaultsKey(key))
		}
	}
	@discardableResult static func delete(_ hint: Hint) -> Bool {
		lock.withLock {
			let key = hint.rawValue
			let status = SecItemDelete(query(key) as CFDictionary)
			UserDefaults.standard.removeObject(forKey: defaultsKey(key))
			do {
				let contents = try fileContents()
				if contents[key] != nil { try mirror(key, nil, contents) }
				return status == errSecSuccess || status == errSecItemNotFound
			} catch { return false }
		}
	}
	private static func query(_ key: String) -> [String:Any] {
		[kSecClass as String:kSecClassGenericPassword,
		 kSecAttrService as String:key == identity ? "com.ryuksign.deviceuuid" : "com.ryuksign.premium",
		 kSecAttrAccount as String:key == Hint.premiumActive.rawValue ? "isPremium" : key]
	}
	private static func lookup(_ key: String) throws -> String? {
		var fields = query(key)
		fields[kSecReturnData as String] = true
		fields[kSecMatchLimit as String] = kSecMatchLimitOne
		var result: CFTypeRef?
		let status = SecItemCopyMatching(fields as CFDictionary, &result)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess, let bytes = result as? Data, let value = String(data:bytes,encoding:.utf8),
			  usable(value) else { throw CocoaError(.fileReadUnknown) }
		return value
	}
	private static func add(_ key: String, _ value: String) -> OSStatus {
		var fields = query(key)
		fields[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
		fields[kSecValueData as String] = Data(value.utf8)
		return SecItemAdd(fields as CFDictionary, nil)
	}
	private static var file: URL { URL.applicationSupportDirectory.appendingPathComponent("RyukSign/identity.json") }
	private static func fileContents() throws -> [String:String] {
		do { return try JSONDecoder().decode([String:String].self, from: Data(contentsOf:file)) }
		catch let e as CocoaError where e.code == .fileReadNoSuchFile { return [:] }
	}
	private static func mirror(_ key: String, _ value: String?, _ contents: [String:String]) throws {
		var next = contents
		next[key] = value
		try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
		try JSONEncoder().encode(next).write(to:file,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
	}
	private static func defaultsKey(_ key: String) -> String { "RyukSign.vault." + key }
	private static func usable(_ value: String) -> Bool { !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
	private static func defaults(_ key: String) -> String? { UserDefaults.standard.string(forKey: defaultsKey(key)) }
}
