//
//  AppInstaller.swift
//  RyukSign
//
//  Created by Ryuk
//

import Combine
import Foundation
import SwiftUI
import IDeviceSwift

@MainActor
final class AppInstaller: ObservableObject {
	enum Outcome {
		case installed
		case cancelled
		case exported(URL?)
	}

	let app: AppInfoPresentable
	let viewModel: InstallerStatusViewModel

	@Published var fallbackPage: URL?

	private let _isSharing: Bool
	@Published private(set) var isAwaitingVPN = false
	private var _installationMethod = UserDefaults.standard.integer(forKey: "Feather.installationMethod")
	private var _runTask: Task<Void, Never>?
	private var _progressObserver: AnyCancellable?
	private let _serverMethod = UserDefaults.standard.integer(forKey: "Feather.serverMethod")
	private let _useShareSheet = UserDefaults.standard.bool(forKey: "Feather.useShareSheetForArchiving")

	private var _server: ServerInstaller?
	private var _packageTask: Task<(package: InstallationArchive, exported: URL?), Error>?
	private var _progressTask: Task<Void, Never>?
	private var _progressGeneration: Int?
	private var _progressPeak = 0.0
	private var _statusObserver: AnyCancellable?
	private var _completion: ((Result<Outcome, Error>) -> Void)?
	private var _hasFinished = false
	private var _declineObserver: NSObjectProtocol?
	private var _declineCheck: DispatchWorkItem?
	private var _installedBefore: InstalledAppState?
	private var _packageSize = 0

	init(app: AppInfoPresentable, isSharing: Bool = false) {
		self.app = app
		self._isSharing = isSharing
		self.viewModel = InstallerStatusViewModel(isIdevice: _installationMethod == 1)

		if !isSharing, _installationMethod == 0 {
			_server = try? ServerInstaller(app: app, viewModel: viewModel)
		}
	}

	deinit {
		_progressTask?.cancel()
		_declineCheck?.cancel()
		if let _declineObserver { NotificationCenter.default.removeObserver(_declineObserver) }
	}

	func start(remaining: Int = 1, completion: @escaping (Result<Outcome, Error>) -> Void) {
		guard _completion == nil, !_hasFinished else { return }
		_completion = completion

		guard _isSharing || app.identifier != Bundle.main.bundleIdentifier! || _installationMethod == 1 else {
			_finish(.failure(Self.error(.localized("You cannot update '%@' with itself, please use an alternative tool to update it.", arguments: Bundle.main.name))))
			return
		}

		_statusObserver = viewModel.$status
			.receive(on: DispatchQueue.main)
			.sink { [weak self] in self?._handle($0) }

		if !_isSharing {
			JobActivity.shared.begin(.installing, app.name ?? .localized("Unknown"), remaining: remaining)
			_progressObserver = viewModel.objectWillChange
				.throttle(for: 1, scheduler: RunLoop.main, latest: true)
				.sink { [viewModel] in JobActivity.shared.updateInstall(viewModel.overallProgress) }
		}
		_runTask = Task { await _run() }
	}

	func stop() {
		_hasFinished = true
		_completion = nil
		fallbackPage = nil
		_server?.stop()
		_disarmDeclineWatch()
		_statusObserver = nil
		_progressTask?.cancel()
		_progressTask = nil
		_release()
	}

	private func _release() {
		_progressObserver = nil
		_runTask?.cancel()
		_runTask = nil
		_packageTask?.cancel()
		_packageTask = nil
		_server = nil
	}

	// MARK: Pipeline

	private func _run() async {
		guard !_hasFinished else { return }
		let keepAlive = BackgroundTaskManager(
			taskName: "Install",
			expirationTitle: .localized("Installation continuing"),
			expirationBody: .localized("The installation will continue when you reopen the app")
		)
		keepAlive.start()
		defer { keepAlive.stop() }

		do {
			let (package, exported) = try await _package()
			defer { withExtendedLifetime(package) {} }
			guard !_hasFinished else { return }

			guard !_isSharing else {
				_finish(.success(.exported(_useShareSheet ? exported : nil)))
				return
			}

			switch _installationMethod {
			case 1:
				if try await _connect() {
					try await BuiltInTunnel.shared.keepingAwake {
						try await InstallationProxy(viewModel: viewModel)
							.install(at: package.url, suspend: app.identifier == Bundle.main.bundleIdentifier!)
					}
				} else {
					try _switchToServer()
					await _serveForOTA(package)
				}
			default:
				await _serveForOTA(package)
			}
		} catch {
			_progressTask?.cancel()
			_finish(.failure(error))
		}
	}

	private func _switchToServer() throws {
		guard LoopbackVPN.usesServerOnMobileData, app.identifier != Bundle.main.bundleIdentifier else {
			throw Self.error(LoopbackVPN.mobileDataMessage)
		}
		Toast.info(.localized("IDevice installs need Wi-Fi, using Server instead"), systemImage: "antenna.radiowaves.left.and.right")
		_installationMethod = 0
		viewModel.isIDevice = false
		_server = try ServerInstaller(app: app, viewModel: viewModel)
	}

	private func _connect() async throws -> Bool {
		let isDirect = InstallConnection.current == .direct
		let hasVPN = isDirect ? false : await _awaitLoopbackVPN()
		let isBlocked = await LoopbackVPN.isBlockedOnMobileData()
		try Task.checkCancellation()
		if isBlocked { return false }
		if isDirect {
			try await InstallConnection.connectDirectly()
		} else if !hasVPN {
			throw Self.error(LoopbackVPN.notConnectedMessage)
		}
		return true
	}

	private func _awaitLoopbackVPN() async -> Bool {
		guard LoopbackVPN.shouldAutoConnect else { return true }
		isAwaitingVPN = true
		defer { isAwaitingVPN = false }
		return await LoopbackVPN.ensureConnected()
	}

	var isAwaitingPrompt: Bool {
		switch viewModel.status {
		case .ready, .sendingManifest: true
		default: false
		}
	}

	/// Copying and zipping the bundle stays off the main actor; both are long and fully blocking.
	private func _package() async throws -> (package: InstallationArchive, exported: URL?) {
		let handler = ArchiveHandler(app: app, viewModel: viewModel)
		let isSharing = _isSharing
		let useShareSheet = _useShareSheet

		let task = Task.detached(priority: .userInitiated) {
			try await handler.move()
			try Task.checkCancellation()
			let package = try await handler.archive(forExport: isSharing)
			try Task.checkCancellation()

			guard isSharing else { return (package: package, exported: URL?.none) }
			return (package: package, exported: try await handler.moveToArchive(package.url, shouldOpen: !useShareSheet))
		}
		_packageTask = task
		defer { _packageTask = nil }
		return try await task.value
	}

	private func _serveForOTA(_ package: InstallationArchive) async {
		guard let server = _server else {
			_finish(.failure(Self.error(.localized("Could not build the installation link, check your connection and try again."))))
			return
		}

		guard !_hasFinished else { return }
		server.package = package
		_packageSize = (try? package.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

		if _serverMethod == 1 {
			viewModel.status = .sendingManifest
			server.manifestUrl = await ManifestService.resolve(for: app, payload: server.payloadEndpoint)
		}

		var failure = server.startupError
		if failure == nil {
			failure = await server.selfCheck()
		}

		guard !_hasFinished else { return }
		switch viewModel.status {
		case .none, .sendingManifest: break
		default: return
		}
		if let id = app.identifier {
			_installedBefore = InstalledAppState.current(for: id)
		}
		FileLogger.log("sending \(app.identifier ?? "?") \(app.version ?? "?"), installed: \(_installedBefore?.description ?? "none")", category: "install")

		viewModel.status = failure.map { .broken($0) } ?? .ready
	}

	// MARK: Status

	private func _handle(_ status: InstallerStatusViewModel.InstallerStatus) {
		guard !_hasFinished else { return }
		switch status {
		case .ready where _installationMethod == 0:
			_armDeclineWatch()
			_openInstall(_serverMethod == 0 ? _server?.iTunesLink : _server?.iTunesLinkExternal)
		case .sendingManifest where _progressTask == nil:
			_armDeclineWatch()
		case .sendingPayload:
			fallbackPage = nil
			_disarmDeclineWatch()
		case .installing where _installationMethod == 0:
			fallbackPage = nil
			_disarmDeclineWatch()
			_startProgressPolling()
		case .completed(let result):
			_progressTask?.cancel()
			_progressTask = nil
			_finish(result.map { .installed })
		case .broken(let error):
			_progressTask?.cancel()
			_progressTask = nil
			_finish(.failure(error))
		default:
			break
		}
	}

	private func _openInstall(_ link: String?) {
		guard let link, let url = URL(string: link) else {
			_finish(.failure(Self.error(.localized("Could not build the installation link, check your connection and try again."))))
			return
		}

		FileLogger.log("opening \(link)", category: "install")

		UIApplication.shared.open(url) { [weak self] opened in
			guard let self, !self._hasFinished else { return }
			FileLogger.log("itms-services accepted by iOS: \(opened)", category: "install")

			if !opened {
				switch self.viewModel.status {
				case .ready, .sendingManifest: break
				default: return
				}
				FileLogger.error("iOS refused the scheme, falling back to the redirect page", category: "install")
				self.fallbackPage = self._server?.pageEndpoint
			}
		}
	}

	// Declining iOS's install prompt never reports back.
	private func _armDeclineWatch() {
		guard _declineObserver == nil else { return }

		_declineObserver = NotificationCenter.default.addObserver(
			forName: UIApplication.didBecomeActiveNotification,
			object: nil,
			queue: .main
		) { [weak self] _ in
			MainActor.assumeIsolated { self?._scheduleDeclineCheck(after: 3) }
		}

		_scheduleDeclineCheck(after: 60)
	}

	private func _scheduleDeclineCheck(after delay: TimeInterval) {
		_declineCheck?.cancel()

		let work = DispatchWorkItem { [weak self] in
			guard let self, self.fallbackPage == nil else { return }
			switch self.viewModel.status {
			case .ready, .sendingManifest: Task { await self._cancelIfIdle() }
			default: break
			}
		}

		_declineCheck = work
		DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
	}

	// Slow manifest fetch can mimic a decline.
	private func _cancelIfIdle() async {
		if let id = app.identifier, (UIApplication.installProgress(for: id) ?? 0) > 0 { return }
		guard fallbackPage == nil else { return }
		switch viewModel.status {
		case .ready, .sendingManifest: _finish(.success(.cancelled))
		default: break
		}
	}

	private func _disarmDeclineWatch() {
		_declineCheck?.cancel()
		_declineCheck = nil

		if let _declineObserver {
			NotificationCenter.default.removeObserver(_declineObserver)
		}
		_declineObserver = nil
	}

	private func _finish(_ result: Result<Outcome, Error>) {
		guard !_hasFinished else { return }
		_hasFinished = true
		_disarmDeclineWatch()
		_progressTask?.cancel()
		_progressTask = nil
		_server?.stop()
		_statusObserver = nil
		fallbackPage = nil

		if case .failure(let error) = result, !viewModel.isFailed {
			viewModel.status = .broken(error)
		}

		let completion = _completion
		if case .success(.installed) = result {
			InstallHistory.shared.record(app, .installed)
		}
		_completion = nil
		_release()
		completion?(result)
	}

	static let detectsRejectionKey = "RyukSign.detectFailedInstalls"

	private static var detectsRejection: Bool {
		UserDefaults.standard.object(forKey: detectsRejectionKey) as? Bool ?? true
	}

	private static func error(_ message: String) -> Error {
		NSError(domain: "Install", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
	}

	// MARK: Progress

	private func _startProgressPolling() {
		guard let bundleID = app.identifier, let reads = _server?.payloadReads,
			let window = reads.idleWindow, window.generation != _progressGeneration else { return }
		_progressTask?.cancel()
		_progressGeneration = window.generation
		let before = _installedBefore
		// installd can sit on one value for minutes while it unpacks and verifies a big app.
		let stallLimit = 60 + 60 * Double(_packageSize) / 1_000_000_000

		_progressTask = Task.detached(priority: .utility) { [weak self] in
			let pollingStarted = window.since
			var startedAt: Date?
			var logged = -1.0
			var last = 0.0
			var lastChange = pollingStarted
			var zeroSince: Date?
			var nextStateCheck = Date()

			while !Task.isCancelled, reads.idleWindow?.generation == window.generation {
				let raw = UIApplication.installProgress(for: bundleID) ?? 0.0
				guard let (hasStarted, delivered) = await self?._sampleProgress(raw: raw) else { return }
				let now = Date()

				if raw > 0, startedAt == nil { startedAt = now }
				if raw != last {
					last = raw
					lastChange = now
				}
				zeroSince = raw == 0 ? zeroSince ?? now : nil

				if abs(raw - logged) >= 0.1 || (raw == 0) != (logged == 0) {
					FileLogger.log("progress \(bundleID): \(raw)", category: "install")
					logged = raw
				}

				var endReason: String?
				if hasStarted, let zeroSince, now.timeIntervalSince(zeroSince) > 2 {
					endReason = "progress ended"
				} else if !hasStarted, delivered, now.timeIntervalSince(pollingStarted) > 20 {
					endReason = "progress hidden"
				} else if !hasStarted, now.timeIntervalSince(pollingStarted) > 120 {
					endReason = "never started"
				} else if hasStarted, now.timeIntervalSince(lastChange) > stallLimit {
					endReason = "progress stuck at \(raw) for \(Int(stallLimit))s"
				} else if !(now < nextStateCheck) {
					// Tiny apps can finish between samples, and iOS doesn't always reset progress afterwards.
					nextStateCheck = now.addingTimeInterval(1)
					if let current = InstalledAppState.current(for: bundleID), current != before {
						endReason = "installed app changed"
					}
				}

				if let endReason {
					await self?._verifyInstall(reason: endReason, delivered: delivered, before: before, generation: window.generation)
					break
				}

				// Small apps finish within seconds and need dense samples; long installs don't.
				let isLongInstall = startedAt.map { now.timeIntervalSince($0) > 5 } ?? false
				try? await Task.sleep(nanoseconds: isLongInstall ? 250_000_000 : 50_000_000)
			}
		}
	}

	private func _sampleProgress(raw: Double) -> (hasStarted: Bool, delivered: Bool) {
		// A range retry restarts the deadlines, not the install. Keep its peak across watchers.
		_progressPeak = max(_progressPeak, raw)
		let delivered = viewModel.uploadProgress >= 1
		if !Task.isCancelled, case .installing = viewModel.status {
			let value = min(1.0, max(viewModel.uploadProgress * 0.6, raw) / 0.9)
			if value > viewModel.installProgress { viewModel.installProgress = value }
		}
		return (_progressPeak > 0, delivered)
	}

	// installd only reaches 0.88 once it accepts the app.
	private func _verifyInstall(reason: String, delivered: Bool, before: InstalledAppState?, generation: Int) {
		guard !_hasFinished, case .installing = viewModel.status,
			_server?.payloadReads.claimInstallVerdict(generation: generation) == true else { return }
		let after = app.identifier.flatMap(InstalledAppState.current(for:))
		let peak = _progressPeak
		let started = peak > 0
		let replaced = after != nil && after != before
		FileLogger.log("install ended (\(reason)), started=\(started), delivered=\(delivered), peak=\(peak), installed: \(after?.description ?? "none"), replaced=\(replaced)", category: "install")

		if peak < 0.85, !replaced, started || !delivered, Self.detectsRejection {
			FileLogger.error("iOS rejected \(app.identifier ?? "?") \(app.version ?? "?")", category: "install")
			let message: String = started || after != nil
				? .localized("iOS couldn't install the app. If a copy is already installed, delete it and try again.")
				: .localized("iOS never started installing the app. Try again.")
			viewModel.status = .broken(Self.error(message))
			return
		}

		viewModel.installProgress = 1.0
		viewModel.status = .completed(.success(()))
	}
}
