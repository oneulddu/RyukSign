//
//  SelfUpdateManager.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import CoreData
import UIKit
import IDeviceSwift
import OSLog

enum SelfUpdateMethod: Int {
	case server = 0
	case idevice = 1
}

struct SelfUpdateRelease: Identifiable, Equatable {
	let id: Int
	let tag: String
	let version: String
	let title: String
	let notes: String
	let publishedAt: Date?
	let downloadURL: URL?
	let isPrerelease: Bool
	let isSemver: Bool

	enum Change { case update, reinstall, downgrade }
	var change: Change {
		switch SelfUpdateManager.compare(version, SelfUpdateManager.currentVersion) {
		case .orderedDescending: .update
		case .orderedSame: .reinstall
		case .orderedAscending: .downgrade
		}
	}
	var isInstalled: Bool { change == .reinstall }
}

enum SelfUpdatePhase: Equatable {
	case idle
	case downloading(Double)
	case importing
	case signing
	case installing
	case done
	case failed(String)
}

final class SelfUpdateManager: NSObject, ObservableObject {
	static let shared = SelfUpdateManager()

	@Published private(set) var latest: SelfUpdateRelease?
	@Published private(set) var latestSemver: SelfUpdateRelease?
	@Published private(set) var available: SelfUpdateRelease?
	@Published private(set) var isChecking = false
	private(set) var lastCheckFailed = false
	@Published var phase: SelfUpdatePhase = .idle
	@Published var installProgress: Double = 0
	@Published var presentUpdatePrompt = false

	// This fork's builds carry fixes the original repository's releases lack.
	private let _repo = "oneulddu/RyukSign"
	private let _perPage = 30
	static let autoCheckKey = "Feather.selfUpdateAutoCheck"

	private enum Keys {
		static let ignored = "Feather.selfUpdateIgnored"
		static let certIndex = "Feather.selfUpdateCertIndex"
		static let method = "Feather.selfUpdateMethod"
	}

	private var _flow: Task<Void, Never>?
	private var _downloadTask: URLSessionDownloadTask?
	private var _isShown = false

	private let now: () -> Date
	private static let automaticInterval: TimeInterval = 5 * 60
	private var lastAutomaticAttempt: Date?
	private var checkTask: Task<Void, Never>?
	private var wantsAutomaticPrompt = false
	private var remindedVersions: Set<String> = []

	private init(now: @escaping () -> Date = Date.init) {
		self.now = now
		super.init()
		UserDefaults.standard.register(defaults: [Self.autoCheckKey: true, Keys.certIndex: -1])
	}

	// MARK: - Settings

	var isAutoCheckEnabled: Bool {
		get { UserDefaults.standard.bool(forKey: Self.autoCheckKey) }
		set { UserDefaults.standard.set(newValue, forKey: Self.autoCheckKey) }
	}

	var certIndex: Int {
		get { UserDefaults.standard.integer(forKey: Keys.certIndex) }
		set { UserDefaults.standard.set(newValue, forKey: Keys.certIndex); objectWillChange.send() }
	}

	var ignoredVersions: Set<String> {
		Set(UserDefaults.standard.stringArray(forKey: Keys.ignored) ?? [])
	}

	func resolvedCertificate() -> CertificatePair? {
		Storage.shared.selfUpdateCertificate()
	}

	var method: SelfUpdateMethod {
		get { SelfUpdateMethod(rawValue: UserDefaults.standard.integer(forKey: Keys.method)) ?? .server }
		set { UserDefaults.standard.set(newValue.rawValue, forKey: Keys.method); objectWillChange.send() }
	}

	var serverBaseURL: URL? {
		guard
			let url = Bundle.main.url(forResource: "SelfUpdateConfig", withExtension: "plist"),
			let dict = NSDictionary(contentsOf: url),
			let base = (dict["ServerBaseURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
			let components = URLComponents(string: base),
			components.scheme?.lowercased() == "https",
			let host = components.host, !host.isEmpty,
			components.user == nil, components.password == nil
		else { return nil }
		return components.url
	}

	var isServerConfigured: Bool { serverBaseURL != nil }

	var hasPairing: Bool {
		InstallConnection.current.isPaired
	}

	var canSelfInstall: Bool {
		switch method {
		case .server: return isServerConfigured
		case .idevice: return hasPairing
		}
	}

	func ignore(_ version: String) {
		var set = ignoredVersions
		set.insert(version)
		UserDefaults.standard.set(Array(set), forKey: Keys.ignored)
		recomputeAvailable()
	}

	func unignore(_ version: String) {
		var set = ignoredVersions
		set.remove(version)
		UserDefaults.standard.set(Array(set), forKey: Keys.ignored)
		recomputeAvailable()
	}

	// MARK: - Check

	func remindLaterVersion(_ version: String) {
		remindedVersions.insert(version)
		if available?.version == version { presentUpdatePrompt = false }
	}

	var automaticRelease: SelfUpdateRelease? {
		guard isAutoCheckEnabled, let available, !remindedVersions.contains(available.version) else { return nil }
		return available
	}

	@MainActor
	func check(automatically: Bool = false) async {
		if automatically {
			let attempt = now()
			guard isAutoCheckEnabled,
				  lastAutomaticAttempt.map({ attempt.timeIntervalSince($0) >= Self.automaticInterval }) ?? true
			else {
				await checkTask?.value
				return
			}
			lastAutomaticAttempt = attempt
			wantsAutomaticPrompt = true
			presentUpdatePrompt = false
		}
		if let checkTask { await checkTask.value; return }
		isChecking = true
		let task = Task {
			defer {
				isChecking = false
				checkTask = nil
				wantsAutomaticPrompt = false
			}

			do {
				let releases = try await fetchReleases(page: 1)
				latest = releases.first { !$0.isPrerelease } ?? releases.first
				latestSemver = releases.filter { $0.isSemver && !$0.isPrerelease }
					.max { Self.compare($0.version, $1.version) == .orderedAscending }
				recomputeAvailable()
				lastCheckFailed = false
				if wantsAutomaticPrompt, automaticRelease != nil {
					presentUpdatePrompt = true
				}
			} catch {
				lastCheckFailed = true
				Logger.misc.error("Self-update check failed: \(error.localizedDescription)")
			}
		}
		checkTask = task
		await task.value
	}

	private func recomputeAvailable() {
		let current = Self.currentVersion
		guard let candidate = latestSemver, Self.isSemver(current) else { available = nil; return }
		let isNewer = Self.compare(candidate.version, current) == .orderedDescending
		available = (isNewer && !ignoredVersions.contains(candidate.version)) ? candidate : nil
	}

	// MARK: - Releases fetch (paginated)

	func fetchReleases(page: Int) async throws -> [SelfUpdateRelease] {
		var comps = URLComponents(string: "https://api.github.com/repos/\(_repo)/releases")!
		comps.queryItems = [
			URLQueryItem(name: "per_page", value: String(_perPage)),
			URLQueryItem(name: "page", value: String(page))
		]
		var request = URLRequest(url: comps.url!)
		request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

		let (data, response) = try await URLSession.shared.data(for: request)
		guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
			throw NSError(domain: "SelfUpdate", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("Couldn't reach GitHub releases.")])
		}

		guard let raw = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
			throw URLError(.cannotParseResponse)
		}
		return raw.compactMap(Self.parse)
	}

	private static func parse(_ json: [String: Any]) -> SelfUpdateRelease? {
		guard
			let id = json["id"] as? Int,
			let tag = json["tag_name"] as? String
		else { return nil }

		let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
		guard version.first?.isNumber == true else { return nil }

		let assets = json["assets"] as? [[String: Any]] ?? []
		let ipa = assets.first { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }
		let downloadURL = (ipa?["browser_download_url"] as? String).flatMap(URL.init)

		var published: Date?
		if let str = json["published_at"] as? String {
			published = ISO8601DateFormatter().date(from: str)
		}

		return SelfUpdateRelease(
			id: id,
			tag: tag,
			version: version,
			title: (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag,
			notes: (json["body"] as? String) ?? "",
			publishedAt: published,
			downloadURL: downloadURL,
			isPrerelease: (json["prerelease"] as? Bool) ?? false,
			isSemver: Self.isSemver(version)
		)
	}

	static var currentVersion: String {
		let base = Bundle.main.version
		guard let revision = Bundle.main.infoDictionary?["RyukSignRevision"] as? String,
			  revision != "0" else { return base }
		return "\(base)-r\(revision)"
	}

	static func isSemver(_ version: String) -> Bool {
		version.range(of: #"^[0-9]+(\.[0-9]+){2}(-r[1-9][0-9]*)?\z"#, options: .regularExpression) != nil
	}

	// MARK: - Version compare

	static func compare(_ a: String, _ b: String) -> ComparisonResult {
		a.compare(b, options: .numeric)
	}

	// MARK: - Install

	/// One cancellable task per run, cancelling on sheet dismiss stops the poll republishing
	@MainActor
	func beginUpdate(to release: SelfUpdateRelease) {
		cancelFlow()
		_flow = Task { await performUpdate(to: release) }
	}

	@MainActor
	func setShown(_ isShown: Bool) {
		_isShown = isShown
		if !isShown, phase != .installing { endFlow() }
	}

	@MainActor
	private func cancelFlow() {
		_flow?.cancel()
		_flow = nil
		_downloadTask?.cancel()
		_downloadTask = nil
	}

	@MainActor
	func endFlow() {
		cancelFlow()
		if case .failed = phase {} else {
			phase = .idle
			installProgress = 0
		}
	}

	@MainActor
	private func performUpdate(to release: SelfUpdateRelease) async {
		guard !Task.isCancelled else { return }
		guard canSelfInstall else {
			let message: String = method == .server
				? .localized("The updater server isn't available in this build.")
				: .localized("IDevice updates need a pairing file. Set it up in Installation settings, or switch to Server.")
			phase = .failed(message)
			return
		}
		guard let certificate = resolvedCertificate() else {
			phase = .failed(.localized("No signing certificate selected. Choose one in Update settings."))
			return
		}

		installProgress = 0
		FileLogger.log("Update \(release.version) [\(method == .server ? "server" : "idevice")] cert=\(certificate.nickname ?? Storage.shared.getProvisionFileDecoded(for: certificate)?.Name ?? "?")", category: "update")

		let keepAlive = BackgroundTaskManager(
			taskName: "SelfUpdate",
			expirationTitle: .localized("Update continuing"),
			expirationBody: .localized("The update will continue when you reopen the app")
		)
		keepAlive.start()
		defer {
			keepAlive.stop()
			if !Task.isCancelled, !_isShown {
				if case .failed(let message) = phase { Toast.error(message) }
				phase = .idle
			}
		}

		do {
			switch method {
			case .server:
				let installed = try await installViaServer(release: release, certificate: certificate)
				try Task.checkCancellation()
				phase = installed ? .done : .idle
			case .idevice:
				try await installViaIDevice(release: release, certificate: certificate)
				try Task.checkCancellation()
				phase = .done
			}
		} catch {
			guard !Task.isCancelled else { return }
			if error is CancellationError || (error as? URLError)?.code == .cancelled {
				phase = .idle
				return
			}
			let reason = Self.describe(error)
			Logger.misc.error("Self-update failed: \(reason)")
			FileLogger.error("Failed: version=\(release.version) — \(reason)", category: "update")
			phase = .failed(reason)
		}
	}

	/// IDeviceSwift errors hide their text behind no LocalizedError, so reflect out the real message.
	static func describe(_ error: Error) -> String {
		var message: String?
		var code: Int?
		for child in Mirror(reflecting: error).children {
			if child.label == "_message", let value = child.value as? String, !value.isEmpty { message = value }
			if child.label == "_code", let value = child.value as? Int32 { code = Int(value) }
		}
		guard let message else { return error.localizedDescription }
		if let code, code != 0, code != -7001 { return "\(message) (\(code))" }
		return message
	}

	@MainActor
	private func installViaServer(release: SelfUpdateRelease, certificate: CertificatePair) async throws -> Bool {
		phase = .signing
		let installURL = try await requestServerSign(version: release.version, certificate: certificate)
		try Task.checkCancellation()
		phase = .installing
		guard await UIApplication.shared.open(installURL) else { return false }
		return await pollInstallProgress()
	}

	/// True once the OTA install begins; false if it never starts (prompt dismissed) so the UI can reset.
	@MainActor
	private func pollInstallProgress() async -> Bool {
		guard let bundleId = Bundle.main.bundleIdentifier else { return false }
		var started = false
		var ticks = 0
		while ticks < 2400 && !Task.isCancelled {
			let raw = UIApplication.installProgress(for: bundleId) ?? 0
			if raw > 0 { started = true }
			_setInstallProgress(started ? min(1, max(0, (raw - 0.6) / 0.3)) : 0)
			if started && raw == 0 {
				_setInstallProgress(1)
				return true
			}
			if !started && ticks > 160 { return false }
			ticks += 1
			try? await Task.sleep(nanoseconds: 250_000_000)
		}
		return started
	}

	private func _setInstallProgress(_ value: Double) {
		if installProgress != value { installProgress = value }
	}

	@MainActor
	private func installViaIDevice(release: SelfUpdateRelease, certificate: CertificatePair) async throws {
		guard let url = release.downloadURL else {
			throw NSError(domain: "SelfUpdate", code: -1,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("This release has no downloadable IPA.")])
		}

		phase = .downloading(0)
		let ipa = try await download(from: url)
		defer { try? FileManager.default.removeItem(at: ipa) }
		try Task.checkCancellation()

		phase = .importing
		let imported = try await withCheckedThrowingContinuation { (c: CheckedContinuation<AppInfoPresentable, Error>) in
			FR.handlePackageFile(ipa, policy: .userImport) { c.resume(with: $0) }
		}

		// A self-update must not leave its temp import/signed entries in the Library, whatever the outcome.
		var scratch: [AppInfoPresentable] = [imported]
		defer { scratch.forEach { Storage.shared.deleteApp(for: $0) } }
		try Task.checkCancellation()

		phase = .signing
		var options = OptionsManager.shared.options
		options.signingOption = .default
		options.appIdentifier = Bundle.main.bundleIdentifier
		options.removeExtensions = false
		// A rebuild is tagged X.Y.Z-rN; writing that tag as the version would make
		// this app non-semver and stop it from ever seeing a later release.
		options.appVersion = release.version.split(separator: "-").first.map(String.init) ?? release.version
		let signed = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Signed, Error>) in
			FR.signPackageFile(imported, using: options, icon: nil, certificate: certificate) { result in
				c.resume(with: result)
			}
		}
		scratch.append(signed)
		try Task.checkCancellation()

		phase = .installing
		let viewModel = InstallerStatusViewModel(isIdevice: true)
		let handler = ArchiveHandler(app: signed, viewModel: viewModel)
		try await handler.move()
		let package = try await handler.archive()
		defer { withExtendedLifetime(package) {} }

		scratch.forEach { Storage.shared.deleteApp(for: $0) }
		scratch.removeAll()

		if InstallConnection.current == .direct {
			try await InstallConnection.connectDirectly()
		} else if LoopbackVPN.shouldAutoConnect, !(await LoopbackVPN.ensureConnected()) {
			throw NSError(domain: "SelfUpdate", code: -7, userInfo: [NSLocalizedDescriptionKey: LoopbackVPN.notConnectedMessage])
		}
		try await BuiltInTunnel.shared.keepingAwake {
			try await InstallationProxy(viewModel: viewModel).install(at: package.url, suspend: true)
		}
	}

	// MARK: - Server signing

	private final class NoSignRedirects: NSObject, URLSessionTaskDelegate {
		func urlSession(_ session: URLSession, task: URLSessionTask,
						willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
						completionHandler: @escaping (URLRequest?) -> Void) {
			completionHandler(nil)
		}
	}

	private static func installURL(_ value: String, relativeTo base: URL) -> URL? {
		guard let link = URLComponents(string: value), link.string == value,
			  link.scheme?.lowercased() == "itms-services",
			  value.dropFirst("itms-services:".count).hasPrefix("//?"),
			  link.fragment == nil, let items = link.queryItems, items.count == 2,
			  items.contains(URLQueryItem(name: "action", value: "download-manifest")),
			  let raw = items.first(where: { $0.name == "url" })?.value,
			  let manifest = URLComponents(string: raw), manifest.string == raw,
			  manifest.scheme?.lowercased() == "https",
			  manifest.user == nil, manifest.password == nil,
			  let host = manifest.percentEncodedHost, !host.isEmpty, !host.contains("%"),
			  let origin = URLComponents(url: base, resolvingAgainstBaseURL: false),
			  host.lowercased() == origin.percentEncodedHost?.lowercased(),
			  manifest.rangeOfPort == nil || manifest.port != nil,
			  (manifest.port ?? 443) == (origin.port ?? 443),
			  manifest.url != nil,
			  let encoded = raw.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
		else { return nil }
		// Open only the validated fields, with the manifest encoded as a single value.
		return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
	}

	private func requestServerSign(version: String, certificate: CertificatePair) async throws -> URL {
		guard let base = serverBaseURL else {
			throw NSError(domain: "SelfUpdate", code: -4,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("The updater server isn't available in this build.")])
		}
		guard
			let p12URL = Storage.shared.getFile(.certificate, from: certificate),
			let provisionURL = Storage.shared.getFile(.provision, from: certificate),
			let p12Data = try? Data(contentsOf: p12URL),
			let provisionData = try? Data(contentsOf: provisionURL)
		else {
			throw NSError(domain: "SelfUpdate", code: -5,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("Selected certificate files are missing.")])
		}

		let boundary = "RyukSign-\(UUID().uuidString)"
		var body = Data()
		func field(_ name: String, _ value: String) {
			body.append("--\(boundary)\r\n")
			body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
			body.append("\(value)\r\n")
		}
		func file(_ name: String, _ filename: String, _ data: Data) {
			body.append("--\(boundary)\r\n")
			body.append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n")
			body.append("Content-Type: application/octet-stream\r\n\r\n")
			body.append(data)
			body.append("\r\n")
		}

		field("version", version)
		field("bundleId", Bundle.main.bundleIdentifier ?? "")
		field("p12password", certificate.password ?? "")
		file("p12", "certificate.p12", p12Data)
		file("provision", "profile.mobileprovision", provisionData)
		body.append("--\(boundary)--\r\n")

		var request = URLRequest(url: base.appendingPathComponent("ryuksign/sign"))
		request.httpMethod = "POST"
		// The server answers only after fetching the release and signing; a client
		// timeout mid-sign makes the retry hit the still-busy signer and fail.
		request.timeoutInterval = 120
		request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

		var lastError: Error = NSError(domain: "SelfUpdate", code: -6,
									   userInfo: [NSLocalizedDescriptionKey: String.localized("The updater server returned no install link.")])

		for attempt in 0..<2 {
			let data: Data, response: URLResponse
			do {
				(data, response) = try await URLSession.shared.upload(for: request, from: body, delegate: NoSignRedirects())
			} catch {
				lastError = error
				if attempt == 0 { try await Task.sleep(nanoseconds: 2_000_000_000); continue }
				throw error
			}

			let status = (response as? HTTPURLResponse)?.statusCode ?? -1
			let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

			if (200..<300).contains(status) {
				guard let install = json?["install"] as? String, let url = Self.installURL(install, relativeTo: base) else {
					throw NSError(domain: "SelfUpdate", code: -6,
								  userInfo: [NSLocalizedDescriptionKey: String.localized("The updater server returned no install link.")])
				}
				return url
			}

			let rawBody = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
			FileLogger.error("sign HTTP \(status): \(rawBody)", category: "update")
			let code = json?["error"] as? String
			lastError = NSError(domain: "SelfUpdate", code: status,
								userInfo: [NSLocalizedDescriptionKey: Self.serverErrorMessage(status: status, code: code)])

			let transient = [500, 502, 503].contains(status)
			if transient && attempt == 0 {
				try await Task.sleep(nanoseconds: 2_000_000_000)
				continue
			}
			throw lastError
		}
		throw lastError
	}

	private static func serverErrorMessage(status: Int, code: String?) -> String {
		switch code {
		case "unknown_version", "bad_version": return .localized("That version isn't a published release.")
		case "bad_cert": return .localized("Couldn't read your certificate. Check the certificate and its password.")
		case "bad_provision", "missing_provision": return .localized("Couldn't read your provisioning profile.")
		case "missing_p12": return .localized("Selected certificate files are missing.")
		case "bundle_not_allowed": return .localized("This build isn't permitted by the updater server.")
		case "rate_limited": return .localized("The updater is busy. Try again in a moment.")
		default:
			if status == 429 { return .localized("The updater is busy. Try again in a moment.") }
			return .localized("The update couldn't be prepared. Please try again.")
		}
	}

	// MARK: - Download

	@MainActor
	private func download(from url: URL) async throws -> URL {
		var observation: NSKeyValueObservation?
		defer {
			observation?.invalidate()
			if !Task.isCancelled { _downloadTask = nil }
		}
		return try await withCheckedThrowingContinuation { continuation in
			let task = URLSession.shared.downloadTask(with: url) { location, _, error in
				continuation.resume(with: Result {
					if let error { throw error }
					guard let location else { throw URLError(.cannotCreateFile) }
					let destination = FileManager.default.temporaryDirectory.appendingPathComponent("SelfUpdate-\(UUID().uuidString).ipa")
					try FileManager.default.moveItem(at: location, to: destination)
					return destination
				})
			}
			_downloadTask = task
			observation = task.progress.observe(\.fractionCompleted) { [weak self, weak task] progress, _ in
				let fraction = progress.fractionCompleted
				Task { @MainActor in
					guard let self, let task, self._downloadTask === task else { return }
					self.phase = .downloading(fraction)
				}
			}
			task.resume()
		}
	}
}

private extension Data {
	mutating func append(_ string: String) {
		append(Data(string.utf8))
	}
}
