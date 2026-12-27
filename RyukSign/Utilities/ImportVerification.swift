import CryptoKit
import Foundation

struct ImportExpectation: Hashable, Codable, Sendable {
	var bundleIdentifier: String?
	var shortVersion: String?
	var buildVersion: String?
	var minimumOSVersion: String?
	var sha256: String?
}

struct VerificationNotice: LocalizedError {
	let rejected: Bool
	let field: String
	let expected: String
	let actual: String

	var errorDescription: String? {
		rejected ? String(localized: "Import rejected") : String(localized: "Compatibility warning")
	}
}

@MainActor enum LibraryScratch {
	private static let owners = NSMapTable<NSString, AnyObject>.strongToWeakObjects()

	static func protect(_ uuid: String, owner: AnyObject) {
		owners.setObject(owner, forKey: uuid as NSString)
	}

	static func release(_ uuid: String) { owners.removeObject(forKey: uuid as NSString) }

	static func contains(_ uuid: String) -> Bool { owners.object(forKey: uuid as NSString) != nil }
}

enum ImportVerification {
	static func verifyBytes(_ file: URL, expected: String?) throws {
		guard let expected else { return }
		guard expected.utf8.count == 64, expected.utf8.allSatisfy({
			(48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
		}) else {
			throw VerificationNotice(rejected: true, field: "Source SHA-256", expected: "64 hexadecimal digits", actual: expected)
		}
		let input = try FileHandle(forReadingFrom: file)
		defer { try? input.close() }
		var hash = SHA256()
		while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty {
			try Task.checkCancellation()
			hash.update(data: data)
		}
		let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
		guard actual == expected.lowercased() else {
			throw VerificationNotice(rejected: true, field: "IPA SHA-256", expected: expected, actual: actual)
		}
	}

	static func inspect(_ app: URL, expecting source: ImportExpectation?, deviceOS: String) throws -> VerificationNotice? {
		let data = try Data(contentsOf: app.appendingPathComponent("Info.plist"))
		guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
			throw CocoaError(.fileReadCorruptFile)
		}
		for (field, expected) in [("CFBundleIdentifier", source?.bundleIdentifier),
								  ("CFBundleShortVersionString", source?.shortVersion), ("CFBundleVersion", source?.buildVersion)] {
			if let expected, info[field] as? String != expected {
				throw VerificationNotice(rejected: true, field: field, expected: expected, actual: info[field] as? String ?? "Missing")
			}
		}
		for minimum in [info["MinimumOSVersion"] as? String, source?.minimumOSVersion].compactMap({ $0 }) {
			if order(minimum, deviceOS) == .orderedDescending {
				return VerificationNotice(rejected: false, field: "Device iOS version", expected: "\(minimum) or later", actual: deviceOS)
			}
		}
		return nil
	}

	static func order(_ lhs: String?, _ rhs: String?) -> ComparisonResult? {
		func components(_ version: String?) -> [UInt]? {
			guard let version, !version.isEmpty else { return nil }
			var result = [UInt]()
			for part in version.split(separator: ".", omittingEmptySubsequences: false) {
				guard part.utf8.allSatisfy({ (48...57).contains($0) }), let value = UInt(part) else { return nil }
				result.append(value)
			}
			while result.last == 0 { result.removeLast() }
			return result
		}
		guard let a = components(lhs), let b = components(rhs) else { return nil }
		return a == b ? .orderedSame : (a.lexicographicallyPrecedes(b) ? .orderedAscending : .orderedDescending)
	}
}
