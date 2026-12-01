import Foundation
import NimbleExtensions

struct AppInspection {
	struct Part: Identifiable {
		let name: String
		let detail: String?
		let bytes: Int64
		let id: URL
	}
	struct SizeSlice: Identifiable {
		let label: String
		let bytes: Int64
		var id: String { label }
	}
	struct Permission: Identifiable {
		let id: String
		let name: String
		let reason: String
	}
	var totalBytes: Int64 = 0
	var sizeBreakdown: [SizeSlice] = []
	var minimumOS: String?
	var builtWithSDK: String?
	var builtWithXcode: String?
	var devices: [String] = []
	var architectures: [String] = []
	var encryptionStatus = LCMachOEncryptionStatus.invalid
	var frameworks: [Part] = []
	var extensions: [Part] = []
	var watchApp: Part?
	var permissions: [Permission] = []
	var urlSchemes: [String] = []
	var backgroundModes: [String] = []
	var languages: [String] = []
	var supportsFiles = false
}

enum AppInspector {
	private static let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]

	private static func contents(_ directory: URL) -> [URL] {
		guard let values = try? directory.resourceValues(forKeys: keys), values.isSymbolicLink == false,
			  values.isDirectory == true else { return [] }
		return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? [])
			.filter { (try? $0.resourceValues(forKeys: keys).isSymbolicLink) == false }
	}

	static func info(in directory: URL) -> [String: Any] {
		let plist = directory.appendingPathComponent("Info.plist")
		guard let values = try? plist.resourceValues(forKeys: keys), values.isSymbolicLink == false,
			  values.isRegularFile == true else { return [:] }
		return NSDictionary(contentsOf: plist) as? [String: Any] ?? [:]
	}

	static func size(of url: URL) -> Int64 {
		guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink == false else { return 0 }
		if values.isRegularFile == true { return Int64(values.fileSize ?? 0) }
		guard values.isDirectory == true, let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
		var bytes: Int64 = 0
		for case let file as URL in files {
			guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink == false else { continue }
			if values.isRegularFile == true { bytes += Int64(values.fileSize ?? 0) }
		}
		return bytes
	}

	static func encryption(of executable: URL?) -> LCMachOEncryptionStatus {
		executable.map { LCMachOEncryptionStatusAtPath($0.path) } ?? .invalid
	}

	static func inspect(_ bundle: URL) -> AppInspection {
		var result = AppInspection()
		let plist = info(in: bundle)
		let executable = try? SigningBundleFiles.executable(in: bundle)
		if let executable {
			result.architectures = LCMachOArchitecturesAtPath(executable.path, &result.encryptionStatus) ?? []
		}
		result.minimumOS = plist["MinimumOSVersion"] as? String
		result.builtWithSDK = (plist["DTPlatformVersion"] as? String).map { "iOS \($0)" } ?? plist["DTSDKName"] as? String
		if let raw = plist["DTXcode"] as? String, let code = Int(raw) {
			result.builtWithXcode = "Xcode \(code / 100).\(code % 100 / 10)" + (code % 10 == 0 ? "" : ".\(code % 10)")
		}
		let devices = [1: "iPhone", 2: "iPad", 3: "Apple TV", 4: "Apple Watch", 6: "Mac", 7: "Apple Vision Pro"]
		result.devices = ((plist["UIDeviceFamily"] as? [Int]) ?? [1]).compactMap { devices[$0] }
		result.permissions = plist.keys.sorted().compactMap { key in
			guard key.hasSuffix("UsageDescription") else { return nil }
			let name = String(key.dropLast("UsageDescription".count).dropFirst(key.hasPrefix("NS") ? 2 : 0))
			return .init(id: key, name: permissionName(name),
						 reason: plist[key] as? String ?? "")
		}
		result.urlSchemes = ((plist["CFBundleURLTypes"] as? [[String: Any]]) ?? []).flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
		let modes = ["audio": "Audio", "location": "Location", "voip": "Calls", "fetch": "Background Fetch",
					 "remote-notification": "Push Notifications", "processing": "Background Processing",
					 "bluetooth-central": "Bluetooth", "bluetooth-peripheral": "Bluetooth",
					 "external-accessory": "Accessories", "nearby-interaction": "Nearby Interaction"]
		result.backgroundModes = ((plist["UIBackgroundModes"] as? [String]) ?? []).map { modes[$0].map(String.localized) ?? $0 }
		result.supportsFiles = plist["UIFileSharingEnabled"] as? Bool == true || plist["LSSupportsOpeningDocumentsInPlace"] as? Bool == true

		var breakdown: [String: Int64] = [:]
		for item in contents(bundle) {
			let name = item.lastPathComponent
			switch name {
			case "Frameworks", "Extensions", "PlugIns":
				for child in contents(item) {
					let bytes = size(of: child)
					let stem = child.deletingPathExtension().lastPathComponent
					if name == "Frameworks" {
						result.frameworks.append(.init(name: stem, detail: child.pathExtension, bytes: bytes, id: child))
						breakdown[.localized("Frameworks"), default: 0] += bytes
					} else if child.pathExtension == "appex" {
						let info = info(in: child)
						let point = (info["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String
							?? (info["EXAppExtensionAttributes"] as? [String: Any])?["EXExtensionPointIdentifier"] as? String
						result.extensions.append(.init(name: info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? stem,
													   detail: point, bytes: bytes, id: child))
						breakdown[.localized("Extensions"), default: 0] += bytes
					} else {
						breakdown[.localized("Other Files"), default: 0] += bytes
					}
				}
			default:
				let bytes = size(of: item)
				let label: String
				if item.resolvingSymlinksInPath().standardizedFileURL == executable {
					label = .localized("App Code")
				} else if name == "Watch" {
					label = .localized("Apple Watch App")
					if bytes > 0 { result.watchApp = .init(name: label, detail: nil, bytes: bytes, id: item) }
				} else if item.pathExtension == "lproj" {
					label = .localized("Languages")
					let code = item.deletingPathExtension().lastPathComponent
					if code != "Base" { result.languages.append(Locale.current.localizedString(forIdentifier: code) ?? code) }
				} else {
					label = name == "Assets.car" ? .localized("Images and Icons") : .localized("Other Files")
				}
				breakdown[label, default: 0] += bytes
			}
		}
		result.languages.sort()
		result.frameworks.sort { $0.bytes > $1.bytes }
		result.extensions.sort { $0.bytes > $1.bytes }
		result.totalBytes = breakdown.values.reduce(0, +)
		result.sizeBreakdown = breakdown.filter { $0.value > 0 }.map { .init(label: $0.key, bytes: $0.value) }.sorted { $0.bytes > $1.bytes }
		return result
	}

	private static func permissionName(_ name: String) -> String {
		switch name {
		case "PhotoLibrary": .localized("Photos")
		case "PhotoLibraryAdd": .localized("Add to Photos")
		case "LocationWhenInUse": .localized("Location While Using")
		case "LocationAlways", "LocationAlwaysAndWhenInUse": .localized("Location Always")
		case "CalendarsFullAccess": .localized("Calendars")
		case "RemindersFullAccess": .localized("Reminders")
		case "BluetoothAlways", "BluetoothPeripheral": .localized("Bluetooth")
		case "HealthShare": .localized("Health (Read)")
		case "HealthUpdate": .localized("Health (Write)")
		case "Motion": .localized("Motion & Fitness")
		case "AppleMusic": .localized("Media & Apple Music")
		case "UserTracking": .localized("Tracking")
		case "HomeKit": .localized("Home")
		case "NFCReader": .localized("NFC")
		default: .localized(name.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression))
		}
	}
}
