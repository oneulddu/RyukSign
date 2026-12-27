import Foundation
import UIKit
import NimbleExtensions
import Security
import X509

struct AppCompatibilityError: LocalizedError {
	let issues: [AppCompatibility.Issue]
	var errorDescription: String? { issues.map(\.message).joined(separator: "\n\n") }
}

enum AppCompatibility {
	enum Issue: Equatable {
		case missingCertificate, certificateExpired(String), certificateRevoked(String)
		case missingIdentity, missingProfile, unusableIdentity, identityNotYetValid(String), invalidProfile, profileExpired(String)
		case lowStorage(neededMB: Int, freeMB: Int)
		case deviceNotInProfile(String), encrypted, unreadableExecutable, needsNewerIOS(String)

		func isBlocking(for mode: Options.SigningOption) -> Bool {
			switch self {
			case .lowStorage: true
			case .missingCertificate, .certificateExpired, .certificateRevoked, .missingIdentity, .missingProfile,
				 .unusableIdentity, .identityNotYetValid, .invalidProfile, .profileExpired: mode == .default
			default: false
			}
		}

		var message: String {
			switch self {
			case .missingCertificate: .localized("Please go to settings and import a valid certificate")
			case .missingIdentity: .localized("The signing identity (.p12) file is missing.")
			case .missingProfile: .localized("The provisioning profile (.mobileprovision) file is missing.")
			case .unusableIdentity: .localized("The signing identity could not be opened with its saved password and private key.")
			case .identityNotYetValid(let name): .localized("The signing certificate for %@ is not valid yet.", arguments: name)
			case .invalidProfile: .localized("The provisioning profile is unreadable or invalid.")
			case .profileExpired(let name): .localized("The provisioning profile for %@ has expired.", arguments: name)
			case .certificateExpired(let name): .localized("%@ has expired. Choose another certificate.", arguments: name)
			case .certificateRevoked(let name): .localized("Apple revoked %@. Choose another certificate.", arguments: name)
			case let .lowStorage(needed, free): .localized("Signing needs about %@ MB, but only %@ MB is free.", arguments: String(needed), String(free))
			case .deviceNotInProfile(let name): .localized("This device is not listed in the provisioning profile for %@.", arguments: name)
			case .encrypted: .localized("This app is encrypted and may not open after signing.")
			case .unreadableExecutable: .localized("The main executable could not be inspected. Its encryption status is unknown.")
			case .needsNewerIOS(let minimum): .localized("This app requires iOS %@ or later.", arguments: minimum)
			}
		}
	}

	struct SigningProfile: Decodable {
		let ExpirationDate: Date
		let TeamIdentifier: [String]
		let ProvisionedDevices: [String]?
		let ProvisionsAllDevices: Bool?
	}

	private enum CredentialFile {
		case missing, unusable, regular(URL)

		init(_ url: URL?) {
			guard let url else { self = .missing; return }
			var st = stat()
			guard lstat(url.path, &st) == 0 else {
				self = errno == ENOENT ? .missing : .unusable
				return
			}
			self = st.st_mode & S_IFMT == S_IFREG ? .regular(url) : .unusable
		}
	}

	private struct SigningCredentials {
		let uuid: String?, nickname: String?
		let password: String, revoked: Bool

		@MainActor init(_ pair: CertificatePair) {
			uuid = pair.uuid
			nickname = pair.nickname
			password = pair.password ?? ""
			revoked = pair.revoked
		}

		private func files() -> (CredentialFile, CredentialFile) {
			guard let uuid else { return (.missing, .missing) }
			let manager = FileManager.default
			do {
				let entries = try manager.contentsOfDirectory(at: manager.certificates(uuid), includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
				func file(_ kind: Storage.FileRequest) -> CredentialFile {
					CredentialFile(entries.first { $0.pathExtension == kind.rawValue })
				}
				return (file(.certificate), file(.provision))
			} catch CocoaError.fileReadNoSuchFile {
				return (.missing, .missing)
			} catch {
				return (.unusable, .unusable)
			}
		}

		private func certificateData(at file: URL) -> Data? {
			guard let data = try? Data(contentsOf: file) else { return nil }
			var options: [String: Any] = [kSecImportExportPassphrase as String: password]
			if #available(iOS 18, macOS 15, *) {
				options[kSecImportToMemoryOnly as String] = true
			}
			var items: CFArray?
			let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
			// Security rejects some AES-wrapped identities and empty PKCS#12 passphrases.
			if status == errSecDecode || (status == errSecAuthFailed && password.isEmpty) {
				guard let der = RSIdentityLeafDER(data, password),
					  let certificate = SecCertificateCreateWithData(nil, der as CFData),
					  SecCertificateCopyKey(certificate) != nil else { return nil }
				return SecCertificateCopyData(certificate) as Data
			}
			guard status == errSecSuccess,
				  let entry = (items as? [[String: Any]])?.first,
				  let identity = entry[kSecImportItemIdentity as String],
				  CFGetTypeID(identity as CFTypeRef) == SecIdentityGetTypeID() else { return nil }
			var certificate: SecCertificate?
			guard SecIdentityCopyCertificate(identity as! SecIdentity, &certificate) == errSecSuccess,
				  let certificate else { return nil }
			return SecCertificateCopyData(certificate) as Data
		}

		func issues(at now: Date) -> [Issue] {
			let name = nickname ?? .localized("This certificate")
			let (key, profile) = files()
			var issues: [Issue] = revoked ? [.certificateRevoked(name)] : []
			switch key {
			case .missing: issues.append(.missingIdentity)
			case .unusable: issues.append(.unusableIdentity)
			case .regular(let file):
				if let der = certificateData(at: file),
				   let leaf = try? X509.Certificate(derEncoded: Array(der)) {
					if now < leaf.notValidBefore { issues.append(.identityNotYetValid(name)) }
					if !(now < leaf.notValidAfter) { issues.append(.certificateExpired(name)) }
				} else {
					issues.append(.unusableIdentity)
				}
			}
			switch profile {
			case .missing: issues.append(.missingProfile)
			case .unusable: issues.append(.invalidProfile)
			case .regular(let file):
				if let profile = CertificateReader.decode(SigningProfile.self, from: file),
				   profile.TeamIdentifier.first?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
					if !(now < profile.ExpirationDate) { issues.append(.profileExpired(name)) }
					if deviceIsListed(in: profile) == false { issues.append(.deviceNotInProfile(name)) }
				} else {
					issues.append(.invalidProfile)
				}
			}
			return issues
		}
	}

	@MainActor static func issues(for app: AppInfoPresentable, certificate: CertificatePair?, options: Options) async -> [Issue] {
		let credentials: SigningCredentials?
		switch options.signingOption {
		case .default:
			guard let certificate else { return [.missingCertificate] }
			credentials = SigningCredentials(certificate)
		case .onlyModify:
			credentials = nil
		}
		let uuid = app.uuid, signed = app.isSigned
		let systemVersion = UIDevice.current.systemVersion
		return await Task.detached(priority: .userInitiated) {
			var issues = credentials?.issues(at: Date()) ?? []
			let manager = FileManager.default
			guard let uuid, let bundle = manager.getPath(in: signed ? manager.signed(uuid) : manager.unsigned(uuid), for: "app")
			else { return issues + [.unreadableExecutable] }
			let bytesPerMB: Int64 = 1_048_576
			// Reserve room for the working copy, its archive, and signing overhead.
			let needed = Int(2.2 * Double(AppInspector.size(of: bundle)) / Double(bytesPerMB)) + 50
			if let bytes = try? bundle.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
				let free = Int(bytes / bytesPerMB)
				if free < needed { issues.append(.lowStorage(neededMB: needed, freeMB: free)) }
			}
			let executable = try? SigningBundleFiles.executable(in: bundle)
			switch AppInspector.encryption(of: executable) {
			case .clear: break
			case .encrypted: issues.append(.encrypted)
			default: issues.append(.unreadableExecutable)
			}
			let plist = NSMutableDictionary(dictionary: AppInspector.info(in: bundle))
			InfoPlistPlan.apply(options, to: plist)
			if let minimum = plist["MinimumOSVersion"] as? String, isVersion(minimum, newerThan: systemVersion) {
				issues.append(.needsNewerIOS(minimum))
			}
			return issues
		}.value
	}

	static func deviceIsListed(in profile: SigningProfile) -> Bool? {
		guard profile.ProvisionsAllDevices != true, let devices = profile.ProvisionedDevices,
			  let udid = deviceUDID() else { return nil }
		return devices.contains { $0.caseInsensitiveCompare(udid) == .orderedSame }
	}

	static func deviceUDID() -> String? {
		let pairing = URL.documentsDirectory.appendingPathComponent("pairingFile.plist")
		if let plist = NSDictionary(contentsOf: pairing), let udid = plist["UDID"] as? String, !udid.isEmpty {
			return udid
		}
		guard let udid = MobileGestalt().getStringForName("UniqueDeviceID"), !udid.isEmpty else { return nil }
		return udid
	}

	static func isVersion(_ version: String, newerThan other: String) -> Bool {
		let lhs = version.split(separator: ".").map { Int($0) ?? 0 }
		let rhs = other.split(separator: ".").map { Int($0) ?? 0 }
		for index in 0..<max(lhs.count, rhs.count) {
			let a = index < lhs.count ? lhs[index] : 0
			let b = index < rhs.count ? rhs[index] : 0
			if a != b { return a > b }
		}
		return false
	}
}
