//
//  DownloadManager.swift
//  RyukSign
//
//  Created by samara on 3.05.2025.
//

import Foundation
import Combine
import Network
import UIKit
import UserNotifications
import BackgroundTasks
import AltSourceKit
#if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif

class DownloadManager: NSObject, ObservableObject {
	static let shared = DownloadManager()

	protocol ErrorDelegate: AnyObject {
		func showUIErrorMessage(title: String, message: String)
	}
	
	weak var errorDelegate: ErrorDelegate?
	
	@Published var downloads: [Download] = []
	@Published var recent: [DownloadRecord] = []
	var hasDeliveredBackgroundEvents = false
	private var _pausedSince: Date?
	private var unfinishedObserver: AnyCancellable?
	@Published var currentDownloadSpeed: Int64 = 0

	var manualDownloads: [Download] {
		downloads.filter { isManualDownload($0.id) }
	}

	var activeNetworkDownloads: [Download] {
		downloads.filter { !$0.onlyArchiving && ($0.isActive || $0.progress > 0) && $0.progress < 1.0 && !$0.isPaused }
	}

	/// Unpacking or auto signing. Both hold the keep-alive open.
	var processingDownloads: [Download] {
		downloads.filter { $0.phase == .importing || $0.phase == .signing }
	}

	var hasUnfinishedWork: Bool {
		downloads.contains {
			$0.isActive || $0.isImporting || $0.isSigning
				|| ($0.progress > 0 && $0.progress < 1.0)
				|| ($0.isPaused && !$0.isPausedByUser)
		}
	}

	var _backgroundSession: URLSession!
	var _foregroundSession: URLSession!
	var backgroundCompletionHandler: (() -> Void)?

	var isAppInBackground = false
	var backgroundEntryTime: Date?

	var backgroundTaskManager: BackgroundTaskManager?
	private var importObservers: [ObjectIdentifier: AnyCancellable] = [:]
	private let _network = NWPathMonitor()
	var progressUpdateTimer: Timer?

	// `Any?` so the property carries no availability requirement (ActivityKit is 16.1+, app deploys to 16.0).
	var downloadActivity: Any?

	#if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
	@available(iOS 16.2, *)
	var _downloadActivity: Activity<DownloadActivityAttributes>? {
		get { downloadActivity as? Activity<DownloadActivityAttributes> }
		set { downloadActivity = newValue }
	}
	#endif
	var lastUpdateTime: Date = Date()
	var updateThrottle: TimeInterval = 2.0

	/// Makes the next Live Activity / progress notification skip the update throttle.
	func forceNextProgressUpdate() { lastUpdateTime = .distantPast }
	var activityStateTask: Task<Void, Never>?
	// Guards the race where a Live Activity is mid-creation (`downloadActivity == nil`) and the
	// progress timer would otherwise post a fallback notification.
	var isCreatingLiveActivity = false

	private var speedTracker = DownloadSpeedTracker()
	let resumeStore = DownloadResumeStore(caches: .cachesDirectory, documents: .documentsDirectory)

	var completedDownloadNames: [String] = []
	var isActivityShowingCompletion = false

	// Every download in this Live Activity session, incl. ones downloaded but not yet archived.
	var allActivityDownloads: [String: (fileName: String, downloaded: Int64, total: Int64)] = [:]

	// Downloads that finished downloading (X in the X/Y counter) — distinct from archiving completion.
	var finishedDownloadingIDs: Set<String> = []

	override init() {
		super.init()

		do { try resumeStore.clean() } catch { NSLog("Could not clean obsolete download resume data") }
		let foregroundConfig = URLSessionConfiguration.ephemeral
		foregroundConfig.httpCookieStorage = nil
		foregroundConfig.urlCredentialStorage = nil
		foregroundConfig.urlCache = nil
		foregroundConfig.timeoutIntervalForRequest = 300 // 5 min
		foregroundConfig.timeoutIntervalForResource = 7200 // 2 hours
		foregroundConfig.httpShouldUsePipelining = true
		foregroundConfig.allowsExpensiveNetworkAccess = true
		foregroundConfig.allowsConstrainedNetworkAccess = true
		foregroundConfig.httpMaximumConnectionsPerHost = 10
		foregroundConfig.multipathServiceType = .handover
		foregroundConfig.waitsForConnectivity = false

		_foregroundSession = URLSession(configuration: foregroundConfig, delegate: self, delegateQueue: .main)

		let backgroundConfig: URLSessionConfiguration = URLSessionConfiguration.background(withIdentifier: "ryuk2.anoxclan.com.background")
		backgroundConfig.httpCookieStorage = nil
		backgroundConfig.urlCredentialStorage = nil
		backgroundConfig.isDiscretionary = false // don't wait for ideal conditions
		backgroundConfig.sessionSendsLaunchEvents = true
		backgroundConfig.shouldUseExtendedBackgroundIdleMode = false
		backgroundConfig.timeoutIntervalForRequest = 300 // 5 min
		backgroundConfig.timeoutIntervalForResource = 7200 // 2 hours
		backgroundConfig.httpShouldUsePipelining = true
		backgroundConfig.allowsExpensiveNetworkAccess = true
		backgroundConfig.allowsConstrainedNetworkAccess = true
		backgroundConfig.httpMaximumConnectionsPerHost = 10
		backgroundConfig.waitsForConnectivity = false
		backgroundConfig.networkServiceType = .responsiveData

		_backgroundSession = URLSession(configuration: backgroundConfig, delegate: self, delegateQueue: .main)
		recent = Array(DownloadHistory.shared.records.prefix(Self.recentLimit))
		adoptBackgroundTasks()
		unfinishedObserver = $downloads.dropFirst().receive(on: DispatchQueue.main)
			.sink { [weak self] _ in self?.saveUnfinished() }

		UNUserNotificationCenter.current().delegate = self
		_network.pathUpdateHandler = { [weak self] path in
			if path.status == .satisfied { self?.resumeAllDownloads(byUser: false) }
		}
		_network.start(queue: .main)

		NotificationCenter.default.addObserver(
			self,
			selector: #selector(appWillEnterBackground),
			name: UIApplication.willResignActiveNotification,
			object: nil
		)
		
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(appDidBecomeActive),
			name: UIApplication.didBecomeActiveNotification,
			object: nil
		)
		
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(appWillTerminate),
			name: UIApplication.willTerminateNotification,
			object: nil
		)

		// Live Activity control notifications from the widget extension.
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(handlePauseDownloadsNotification),
			name: NSNotification.Name("PauseDownloads"),
			object: nil
		)

		NotificationCenter.default.addObserver(
			self,
			selector: #selector(handleResumeDownloadsNotification),
			name: NSNotification.Name("ResumeDownloads"),
			object: nil
		)
	}

	deinit {
		_network.cancel()
		NotificationCenter.default.removeObserver(self)
	}
	
	// Audio sessions can only be activated while the app is still foreground.
	private func ensureKeepAlive() {
		guard backgroundTaskManager == nil else { return }

		let manager = BackgroundTaskManager(
			taskName: "DownloadManager",
			expirationTitle: "Downloads continuing",
			expirationBody: "Downloads and imports continue in the background"
		)
		manager.start()
		backgroundTaskManager = manager
		startProgressTimer()
	}

	private func releaseKeepAliveIfIdle() {
		guard !hasUnfinishedWork else { return }
		backgroundTaskManager?.stop()
		backgroundTaskManager = nil
		endProgressTimer()
	}

	func beginImport(for download: Download) {
		download.beginImport()

		// Unpacking has no session callbacks to piggyback on.
		importObservers[ObjectIdentifier(download)] = download.$unpackageProgress
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				self?.updateLiveActivity(activeDownloads: [])
			}

		if isAppInBackground { ensureKeepAlive() }
	}

	func endImport(for download: Download) {
		importObservers.removeValue(forKey: ObjectIdentifier(download))
		download.endImport()
	}

	private func requestNotificationPermissions() {
		Task { @MainActor in _ = await PublicationConsent.shared.authorize() }
	}
	
	@objc private func appWillEnterBackground() {
		isAppInBackground = true
		backgroundEntryTime = Date()

		DispatchQueue.global(qos: .userInitiated).async { [weak self] in
			guard let self = self else { return }

			guard self.hasUnfinishedWork else { return }

			DispatchQueue.main.async {
				self.ensureKeepAlive()
			}
		}
	}

	@objc private func appDidBecomeActive() {
		isAppInBackground = false
		backgroundEntryTime = nil

		backgroundTaskManager?.stop()
		backgroundTaskManager = nil

		let center = UNUserNotificationCenter.current()
		center.getDeliveredNotifications { delivered in
			center.removeDeliveredNotifications(withIdentifiers: delivered.map(\.request.identifier).filter(LocalIntent.isDownloadAlert))
		}

		let hasActiveDownloads = downloads.contains { download in
			(download.isActive && !download.isPaused) ||
			(download.progress > 0 && download.progress < 1.0 && !download.isPaused) ||
			(download.unpackageProgress > 0 && download.unpackageProgress < 1.0)
		}

		let hasPausedDownloads = downloads.contains { download in
			download.isPaused && download.progress > 0 && download.progress < 1.0
		}

		if downloadActivity != nil && !hasActiveDownloads && !hasPausedDownloads && processingDownloads.isEmpty {
			dismissLiveActivityImmediately()
			completedDownloadNames = []
			isActivityShowingCompletion = false
			allActivityDownloads = [:] 
			finishedDownloadingIDs = []
		}

		processPendingDownloads()

		resumeAllDownloads(byUser: false)

		let pausedDownloads = downloads.filter { $0.isPaused }
		if !pausedDownloads.isEmpty && downloadActivity != nil {
			let activeDownloads = self.downloads.filter {
				($0.progress > 0 && $0.progress < 1.0) ||
				($0.unpackageProgress > 0 && $0.unpackageProgress < 1.0)
			}
			if !activeDownloads.isEmpty {
				self.forceNextProgressUpdate()
				self.updateLiveActivity(activeDownloads: activeDownloads)
			}
		}
	}
	
	@objc private func handlePauseDownloadsNotification() {
		DispatchQueue.main.async {
			self.pauseAllDownloads()
		}
	}

	@objc private func handleResumeDownloadsNotification() {
		DispatchQueue.main.async {
			self.resumeFromLiveActivity()
		}
	}

	@objc private func appWillTerminate() {
		// Must finish fast (synchronous, time-limited) to avoid watchdog termination.
		backgroundTaskManager?.stop()
		backgroundTaskManager = nil

		endProgressTimer()

		#if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
		if #available(iOS 16.2, *), let activity = _downloadActivity {
			Task {
				await activity.end(nil, dismissalPolicy: .immediate)
			}
			downloadActivity = nil
		}
		#endif

		for download in downloads {
			download.lifecycle.withLock {
				closeResumeData(for: download)
				download.isCancelled = true
				download.preparation?.cancel()
				if download.task?.taskDescription == nil {
					download.task?.cancel()
					download.task = nil
				}
			}
		}
	}
	
	
	func startProgressTimer() {
		guard progressUpdateTimer == nil else { return }

		let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
			self?.handleProgressTick()
		}

		RunLoop.main.add(timer, forMode: .common)
		progressUpdateTimer = timer
	}

	private func endProgressTimer() {
		progressUpdateTimer?.invalidate()
		progressUpdateTimer = nil
	}

	private func flushPendingProgress() {
		for download in downloads {
			download.lifecycle.withLock {
				guard !download.isCancelled, !download.isPaused else { return }
				download.flushProgress()
			}
		}
	}

	private func handleProgressTick() {
		flushPendingProgress()
		sampleDownloadSpeed()
		if downloads.contains(where: \.isPaused), activeNetworkDownloads.isEmpty, processingDownloads.isEmpty {
			if let since = _pausedSince {
				if Date().timeIntervalSince(since) > 10 * 60 {
					backgroundTaskManager?.stop()
					backgroundTaskManager = nil
					endProgressTimer()
				}
			} else { _pausedSince = Date() }
			return
		}
		_pausedSince = nil

		if isAppInBackground {
			updateMergedProgressNotification()
		} else if activeNetworkDownloads.isEmpty && processingDownloads.isEmpty {
			endProgressTimer()
		}
	}

	private func sampleDownloadSpeed() {
		guard !activeNetworkDownloads.isEmpty else {
			speedTracker.reset()
			if currentDownloadSpeed != 0 { currentDownloadSpeed = 0 }
			return
		}

		// Finished downloads stay in the sum to keep the total monotonic.
		let totalBytes = downloads.reduce(Int64(0)) { $0 + ($1.onlyArchiving ? 0 : $1.bytesDownloaded) }
		let speed = speedTracker.sample(totalBytes: totalBytes)
		if currentDownloadSpeed != speed { currentDownloadSpeed = speed }
	}
	
	private func processPendingDownloads() {
		for download in downloads where !download.isImporting {
			guard let pendingURL = download.pendingFileURL else { continue }
			try? handlePackageFile(url: pendingURL, dl: download)
		}
	}
	
	func saveResumeData(_ data: Data?, for download: Download, task: URLSessionTask) {
		download.lifecycle.withLock {
			guard !download.resumeClosed, !download.isCancelled, download.task === task else { return }
			do { try resumeStore.save(data, id: download.resumeID, freshOnResume: download.freshOnResume ||
				task.currentRequest.map(DownloadTransport.sensitive) == true) }
			catch { NSLog("Could not save protected download resume data") }
		}
	}

	func closeResumeData(for download: Download) {
		download.lifecycle.withLock {
			download.resumeClosed = true
			do { try resumeStore.remove(download.resumeID) } catch { NSLog("Could not remove download resume data") }
		}
	}
	
	// MARK: - Notification Methods

	func updateMergedProgressNotification() {
		// Actively downloading only — archiving doesn't show progress notifications.
		let activeDownloads = downloads.filter {
			(($0.isActive || $0.progress > 0) && $0.progress < 1.0 && !$0.isPaused)
		}

		let pausedDownloads = downloads.filter {
			$0.progress > 0 && $0.progress < 1.0 && $0.isPaused
		}

		guard !activeDownloads.isEmpty || !pausedDownloads.isEmpty else {
			UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["merged_download_progress"])

			guard processingDownloads.isEmpty else {
				updateLiveActivity(activeDownloads: [])
				return
			}

			endLiveActivity()

			releaseKeepAliveIfIdle()

			return
		}

		// Imports (onlyArchiving) are excluded — no network bytes, they'd show a phantom 0% entry.
		if activeDownloads.isEmpty && !pausedDownloads.isEmpty {
			updateLiveActivityWithPausedState(activeDownloads: pausedDownloads)
		} else {
			let downloadingOnly = downloads.filter { !$0.onlyArchiving && $0.progress > 0 && $0.progress < 1.0 && !$0.isPaused }
			updateLiveActivity(activeDownloads: downloadingOnly)
		}

		#if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
		// Live Activities are the primary progress UI; only fall back to a local notification when
		// they're genuinely unavailable. (Don't branch on `downloadActivity != nil` — it's
		// momentarily false mid-creation, which would race a stray notification onscreen.)
		if #available(iOS 16.2, *), ActivityAuthorizationInfo().areActivitiesEnabled {
			if downloadActivity == nil && !isCreatingLiveActivity {
				startLiveActivityIfNeeded()
			}
			UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["merged_download_progress"])
			return
		}
		#endif

		// Network downloads only — imports must not produce a stuck 0% notification.
		let notifiableDownloads = activeDownloads.filter { !$0.onlyArchiving }
		guard !notifiableDownloads.isEmpty else {
			UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["merged_download_progress"])
			return
		}

		let content = UNMutableNotificationContent()

		if notifiableDownloads.count == 1 {
			let download = notifiableDownloads[0]
			let percent = Int(download.progress * 100)
			let bytesFormatted = formatBytes(download.bytesDownloaded)
			let totalFormatted = formatBytes(download.totalBytes)

			content.title = download.fileName
			content.body = "\(bytesFormatted) / \(totalFormatted)"
			content.subtitle = "Progress: \(percent)%"
		} else {
			let totalProgress = notifiableDownloads.reduce(0.0) { $0 + $1.progress }
			let averageProgress = totalProgress / Double(notifiableDownloads.count)
			let percent = Int(averageProgress * 100)

			let totalBytesDownloaded = notifiableDownloads.reduce(Int64(0)) { $0 + $1.bytesDownloaded }
			let totalBytesExpected = notifiableDownloads.reduce(Int64(0)) { $0 + $1.totalBytes }

			let bytesFormatted = formatBytes(totalBytesDownloaded)
			let totalFormatted = formatBytes(totalBytesExpected)

			content.title = "Downloading \(notifiableDownloads.count) files"
			content.subtitle = "Overall Progress: \(percent)%"
			content.body = "\(bytesFormatted) / \(totalFormatted)"
		}

		content.sound = nil
		content.interruptionLevel = .passive

		let request = UNNotificationRequest(
			identifier: "merged_download_progress",
			content: content,
			trigger: nil
		)

		UNUserNotificationCenter.current().add(request)
	}
	
	func sendSystemNotification(title: String, body: String, identifier: String) {
		let content = UNMutableNotificationContent()
		content.title = title
		content.body = body
		content.sound = .default
		
		let request = UNNotificationRequest(
			identifier: identifier,
			content: content,
			trigger: nil
		)
		
		UNUserNotificationCenter.current().add(request)
	}
	
	func sendCompletionNotification(for download: Download, status: String, alert: DownloadAlert = .finished) {
		alert.send(status, body: download.fileName, id: "completion_\(download.id)")
	}

	func showUIErrorMessage(for download: Download, error: NSError) {
		DispatchQueue.main.async {
			let generator = UINotificationFeedbackGenerator()
			generator.notificationOccurred(.error)

			self.errorDelegate?.showUIErrorMessage(
				title: "Failed to download ipa",
				message: error.localizedDescription
			)
		}
	}
	
	// MARK: - Helper Methods
	
	private func formatBytes(_ bytes: Int64) -> String {
		let formatter = ByteCountFormatter()
		formatter.countStyle = .binary
		return formatter.string(fromByteCount: bytes)
	}
	
	// MARK: - Public Methods
	
	func startDownload(from url: URL, id: String = UUID().uuidString, appName: String? = nil, appDescription: String? = nil,
					   privateSource: Bool = false, browserURL: URL? = nil, acquisition: PublicAcquisition? = nil,
					   origin: AppOrigin? = nil, expectation: ImportExpectation? = nil) -> Download {
		let download = Download(id: id, url: url, appName: appName, appDescription: appDescription, expectation: expectation)
		download.origin = origin
		return startDownload(download, privateSource: privateSource, browserURL: browserURL, acquisition: acquisition) { $0.id == id && $0.expectation == expectation }
	}

	private func startDownload(_ download: Download, privateSource: Bool = false, browserURL: URL? = nil,
							   acquisition: PublicAcquisition? = nil, matches: (Download) -> Bool) -> Download {
		requestNotificationPermissions()
		if let existingDownload = downloads.first(where: { !$0.isCancelled && $0.url == download.url && matches($0) }) {
			if existingDownload.acquisition != acquisition { existingDownload.acquisition = nil }
			if privateSource {
				forbidResume(for: existingDownload)
			}
            resumeDownload(existingDownload)
            return existingDownload
        }

		download.acquisition = acquisition
		download.freshOnResume = privateSource
		download.browserDownloadURL = browserURL
        download.isActive = true

		DispatchQueue.main.async {
			// Keep paused entries visible, but never register a canceled start.
			download.lifecycle.lock()
			defer { download.lifecycle.unlock() }
			guard !download.isCancelled, download.isActive || download.isPaused else { return }
			self.objectWillChange.send()
			self.downloads.append(download)

			// Delegate callbacks must be able to find the owner before any bytes arrive.
			if download.isActive && !download.isPaused {
				self.startTransfer(download)
			}

			self.startProgressTimer()

			if self.isAppInBackground {
				self.ensureKeepAlive()
			}

			// BGContinuedProcessingTask keeps work going in the background on iOS 19+.
			if #available(iOS 19.0, *) {
				if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
					appDelegate.submitContinuedProcessingTask()
				}
			}

			Task {
				self.startLiveActivityIfNeeded()
			}
		}

		return download
	}

	func forbidResume(for download: Download) {
		download.lifecycle.withLock {
			download.freshOnResume = true
			closeResumeData(for: download)
		}
	}

	func startTransfer(_ download: Download) {
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		download.preparation?.cancel()
		download.resetProgressThrottle()
		let resumed = download.resumedRequests
		let lookup = download.resumedReleaseLookup
		if RepositoryProvider.provider(for: download.url) != nil || download.url.host?.lowercased() == "github.com" {
			download.repositoryGeneration = download.repositoryGeneration ?? RepositoryProvider.generation
		}
		download.preparation = Task { @MainActor in
			func remember(_ probe: RepositoryRequests?, lookup: RepositoryRequests?) throws {
				try download.lifecycle.withLock {
					try Task.checkCancellation()
					guard download.isActive, !download.isPaused, !download.isCancelled else { throw CancellationError() }
					download.resumedRequests = probe
					download.resumedReleaseLookup = lookup
				}
			}
			do {
				let transport: DownloadTransport
				if let resumed {
					transport = try await DownloadTransport.prepare(resumed, probe: true) { try remember($0, lookup: nil) }
				} else {
					transport = try await DownloadTransport.resolve(download.url, browserURL: download.browserDownloadURL,
						resumedReleaseLookup: lookup, validatesRedirects: true, protectResume: {
						if !Task.isCancelled { self.forbidResume(for: download) }
					}, willReleaseLookup: { try remember(nil, lookup: $0) }, willProbe: { try remember($0, lookup: nil) })
				}
				try download.lifecycle.withLock {
					guard !Task.isCancelled, !download.isCancelled, download.isActive, !download.isPaused else { return }
					if let generation = download.repositoryGeneration, generation != RepositoryProvider.generation {
						throw URLError(.userCancelledAuthentication)
					}
					if transport.freshOnResume { forbidResume(for: download) }
					download.nextRequests = transport.nextRequests
					let data = download.freshOnResume ? nil : resumeStore.load(download.resumeID)
					if data != nil || resumed != nil { download.acquisition = nil }
					download.assetTrace = download.acquisition == nil ? nil : transport.assetTrace
					download.completedAssetPath = nil
					let session = transport.session(inBackground: isAppInBackground, foreground: _foregroundSession, background: _backgroundSession)
					// Resume archives are opaque to nsurlsessiond. Only replay them in process.
					var request = transport.request
					if let agent = UserAgentSettings.value(forSource: download.origin?.source) { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
					download.premiumAttempt = transport.premiumAttempt
					if let url = request.url, download.premiumAttempt?.retains(url, url) != true {
						request.setValue(nil, forHTTPHeaderField: "ryukSignUUID")
						download.premiumAttempt = nil
					}
					let task = data.map { _foregroundSession.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: request)
					if data == nil, session === _backgroundSession { task.taskDescription = download.id }
					download.task = task
					task.priority = 1
					task.resume()
				}
			} catch {
				download.lifecycle.withLock {
					guard !Task.isCancelled, !download.isCancelled, !download.isPaused else { return }
					let cause = (error as? RepositoryRequests.Failure)?.cause ?? error
					if pauseForNetworkError(cause, download: download) { return }
					handleFailure(cause, for: download)
				}
			}
		}
	}

	@MainActor func startGitHubDownload(_ asset: GitHubDownload) {
		guard GitHubSources.shared.contains(asset) else { return }
		let expectation = GitHubBuild.sha256(from: asset.asset.digest).map { ImportExpectation(sha256: $0) }
		let download = Download(id: "FeatherManualDownload_" + asset.id, url: asset.url, appName: asset.asset.name, expectation: expectation)
		download.origin = asset.origin
		_ = startDownload(download, browserURL: asset.asset.browser_download_url) { $0.id == download.id && $0.expectation == expectation }
	}
	
	func startArchive(from url: URL, id: String = UUID().uuidString, appName: String? = nil,
					  sharedCopyCleanup: (() -> Void)? = nil, completion: ((Error?) -> Void)? = nil) -> Download {
		let download = Download(id: id, url: url, onlyArchiving: true, appName: appName)
		download.isActive = true
		download.sharedCopyCleanup = sharedCopyCleanup

		DispatchQueue.main.async {
			download.lifecycle.lock()
			defer { download.lifecycle.unlock() }
			guard !download.isCancelled else { completion?(CancellationError()); return }
			self.objectWillChange.send()
			self.downloads.append(download)
			self.beginImport(for: download)

			download.importTask = FR.handlePackageFile(url, policy: .userImport, download: download) { result in
				DispatchQueue.main.async {
					download.lifecycle.lock()
					defer { download.lifecycle.unlock() }
					download.importTask = nil
					download.removeStagedFiles()
					guard !download.isCancelled else { completion?(CancellationError()); return }
					switch result {
					case .failure(let error):
						UINotificationFeedbackGenerator().notificationOccurred(.error)
						if let completion { completion(error) }
						else if !self.isAppInBackground && !download.verificationExplanationPresented {
							self.errorDelegate?.showUIErrorMessage(title: "Import Failed", message: error.localizedDescription)
						}
						self.finishImport(of: download, succeeded: false, error: error)
					case .success(let app):
						self.objectWillChange.send()
						download.unpackageProgress = 1.0
						completion?(nil)
						self.autoSignOrFinish(app, for: download)
					}
				}
			}
		}

		return download
	}
	
	func resumeDownload(_ download: Download, isRetry: Bool = false) {
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		guard !download.isCancelled else { return }
		download.isPausedByUser = false
		download.note = nil
		if !isRetry { download.retries = 0 }
		guard downloads.contains(where: { $0 === download }) else {
			// A pending start owns a suspended task; registration will resume it.
			if download.isPaused {
				download.isActive = true
				download.isPaused = false
			}
			return
		}
		guard download.isPaused else { return }
		download.task = nil
		download.isActive = true
		download.isPaused = false
		startTransfer(download)
		
		DispatchQueue.main.async {
			self.startProgressTimer()

			let activeDownloads = self.downloads.filter {
				($0.progress > 0 && $0.progress < 1.0) ||
				($0.unpackageProgress > 0 && $0.unpackageProgress < 1.0)
			}
			if !activeDownloads.isEmpty && self.downloadActivity != nil {
				self.forceNextProgressUpdate()
				self.updateLiveActivity(activeDownloads: activeDownloads)
			}
		}
	}

	func pauseDownload(_ download: Download, byUser: Bool = true) {
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		if byUser, download.isPaused {
			download.preparation?.cancel()
			download.note = nil
			download.isPausedByUser = true
			return
		}
		guard download.isActive else { return }
		download.flushProgress()
		guard download.canPause else { return }
		download.note = nil
		download.isPausedByUser = byUser
		download.preparation?.cancel()
		if downloads.contains(where: { $0 === download }), let task = download.task {
			task.cancel { resumeData in
				self.saveResumeData(resumeData, for: download, task: task)
			}
		}
		download.isPaused = true
		download.isActive = false
	}
	
	func cancelDownload(_ download: Download) {
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		download.isCancelled = true
		download.importTask?.cancel()
		download.preparation?.cancel()
		download.task?.cancel()
		download.task = nil
		download.nextRequests = nil
		download.resumedRequests = nil
		download.resumedReleaseLookup = nil
		download.isPaused = false
		download.isActive = false
		download.removeStagedFiles()

		closeResumeData(for: download)

		DispatchQueue.main.async {
			if let index = self.downloads.firstIndex(where: { $0 === download }) {
				self.objectWillChange.send()
				self.endImport(for: download)

				// Drop from tracking so a manually stopped download leaves overall progress.
				self.allActivityDownloads.removeValue(forKey: download.id)
				self.finishedDownloadingIDs.remove(download.id)

				self.downloads.remove(at: index)

				let remainingActiveDownloads = self.downloads.filter {
					$0.progress > 0 && $0.progress < 1.0 && !$0.isPaused
				}

				if !remainingActiveDownloads.isEmpty && self.downloadActivity != nil {
					self.forceNextProgressUpdate()
					self.updateLiveActivity(activeDownloads: remainingActiveDownloads)
				} else {
					self.endLiveActivity()
				}

				self.releaseKeepAliveIfIdle()
			}
		}
	}
	
	func pauseAllDownloads(byUser: Bool = true) {
		for download in downloads {
			pauseDownload(download, byUser: byUser)
		}
		
		DispatchQueue.main.async {
			let activeDownloads = self.downloads.filter {
				($0.progress > 0 && $0.progress < 1.0) ||
				($0.unpackageProgress > 0 && $0.unpackageProgress < 1.0)
			}
			if !activeDownloads.isEmpty && self.downloadActivity != nil {
				self.forceNextProgressUpdate()
				self.updateLiveActivity(activeDownloads: activeDownloads)
			}
		}
	}
	
	func resumeAllDownloads(byUser: Bool = true) {
		for download in downloads {
			download.lifecycle.withLock {
				guard download.isPaused, byUser || (!download.isPausedByUser && download.note == nil) else { return }
				resumeDownload(download)
			}
		}

		if isAppInBackground && hasUnfinishedWork {
			ensureKeepAlive()
		}
	}
	
	func isManualDownload(_ string: String) -> Bool {
		return string.contains("FeatherManualDownload")
	}
	
	func getDownload(by id: String) -> Download? {
		return downloads.first(where: { $0.id == id })
	}
	
	static func sourceAppID(of id: String, url: URL) -> String {
		let suffix = _versionSuffix(url)
		return id.hasSuffix(suffix) ? String(id.dropLast(suffix.count)) : id
	}

	func download(of app: ASRepository.App) -> Download? {
		downloads.first { $0.sourceAppID == app.currentUniqueId }
	}

	func download(for update: AppUpdate) -> Download? {
		update.candidates.lazy.compactMap { self.download(of: $0.app) }.first
	}

	func getDownloadIndex(by id: String) -> Int? {
		return downloads.firstIndex(where: { $0.id == id })
	}
	
	func getDownloadTask(by task: URLSessionDownloadTask) -> Download? {
		return downloads.first { owner in owner.lifecycle.withLock { owner.task === task } }
	}
	
	var nonManualDownloads: [Download] {
		downloads.filter { !isManualDownload($0.id) }
	}

	func handlePackageFile(url: URL, dl: Download) throws {
		guard !dl.isImporting, !dl.isCancelled else { return }

		DispatchQueue.main.async {
			dl.lifecycle.lock()
			defer { dl.lifecycle.unlock() }
			guard !dl.isCancelled else { return }
			self.objectWillChange.send()
			if dl.progress != 1 { dl.progress = 1 }
			// Retry point if the import dies before it finishes.
			dl.pendingFileURL = url
			self.beginImport(for: dl)
		}

		FR.handlePackageFile(url, policy: .userImport, download: dl) { result in
			switch result {
			case .failure(let error):
				UINotificationFeedbackGenerator().notificationOccurred(.error)

				if self.isAppInBackground {
					self.sendSystemNotification(title: .localized("Import Failed"), body: "", identifier: "completion_\(dl.id)")
				} else if !dl.verificationExplanationPresented {
					self.errorDelegate?.showUIErrorMessage(
						title: "Import Failed",
						message: error.localizedDescription
					)
				}

				DispatchQueue.main.async { self.finishImport(of: dl, succeeded: false, error: error) }
			case .success(let app):
				DispatchQueue.main.async {
					dl.removeStagedFiles()
					self.objectWillChange.send()
					dl.unpackageProgress = 1.0
					self.autoSignOrFinish(app, for: dl)
				}
			}
		}
	}

	@MainActor private func autoSignOrFinish(_ app: AppInfoPresentable, for download: Download) {
		guard !download.isCancelled else { return }
		let action = download.action ?? .current
		guard action != .keep else {
			if isAppInBackground { sendCompletionNotification(for: download, status: .localized("Added to Library")) }
			finishImport(of: download, succeeded: true, app: app)
			return
		}

		endImport(for: download)
		objectWillChange.send()
		download.isSigning = true

		let job = AutoSignManager.shared.enqueue(app, installs: action == .install) { download.isCancelled }
		Task { @MainActor in
			let result = await job.value
			guard !download.isCancelled else { return }
			switch result {
			case .success:
				self.report(for: download, status: .localized("Signed")) {
					Toast.success(.localized("Signed successfully"), systemImage: "checkmark.seal.fill")
				}
			case .failure(let held as EscapeScanGate.Held):
				HeldApps.shared.add(app, report: held.report, installs: action == .install)
			case .failure(let error):
				// Keep the import so it can still be signed by hand.
				self.report(for: download, status: .localized("Signing failed"), alert: .problem) {
					Toast.error(error.localizedDescription, duration: .sticky)
				}
			}

			self.objectWillChange.send()
			download.isSigning = false
			let signed = try? result.get()
			self.finishImport(of: download, succeeded: true, app: signed ?? app, signed: signed != nil)
		}
	}

	private func report(for download: Download, status: String, alert: DownloadAlert = .finished, toast: () -> Void) {
		if isAppInBackground {
			sendCompletionNotification(for: download, status: status, alert: alert)
		} else {
			toast()
		}
	}

	private func finishImport(of download: Download, succeeded: Bool, app: AppInfoPresentable? = nil, signed: Bool = false, error: Error? = nil) {
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		guard !download.isCancelled else { return }
		record(download, outcome: succeeded ? (signed ? .signed : .imported) : .failed, error: error, app: app)
		closeResumeData(for: download)
		download.removeStagedFiles()
		download.isActive = false
		endImport(for: download)
		if let app {
			MainActor.assumeIsolated { GitHubAppInfo.learn(from: app, download: download) }
		}

		// Drop from activity tracking only once archiving completes (not on download finish).
		if succeeded {
			completedDownloadNames.append(download.fileName)
			allActivityDownloads.removeValue(forKey: download.id)
			finishedDownloadingIDs.remove(download.id)
		}

		// Snapshot before removing this one.
		let isLastDownload = !downloads.contains { other in
			other !== download &&
			(other.isActive || other.isSigning || (other.progress > 0 && other.progress < 1.0) || (other.unpackageProgress > 0 && other.unpackageProgress < 1.0))
		}

		if let index = downloads.firstIndex(where: { $0 === download }) {
			downloads.remove(at: index)
		}

		finishBackgroundEvents()
		guard isLastDownload else { return }

		// Background archiving needs no completion state; foreground keeps it until reopened.
		if isAppInBackground {
			dismissLiveActivityImmediately()
		} else {
			endLiveActivity()
		}
	}
}

// MARK: - Source Apps
extension DownloadManager {
	private static func _versionSuffix(_ url: URL) -> String { "#" + url.absoluteString }

	@MainActor
	@discardableResult
	func startDownload(
		for app: ASRepository.App,
		from source: String? = nil,
		version: ASRepository.App.Version? = nil,
		then action: AutoSignManager.Action? = nil
	) -> Download? {
		let selected = version ?? app.currentAppVersion
		guard let url = selected?.downloadURL ?? (version == nil ? app.downloadURL : nil),
			  let privateSource = SourcesViewModel.shared.requiresFreshDownload(for: app, downloadURL: url) else { return nil }

		let artifact = selected?.downloadURL == url ? selected : nil
		let sha256: String?
		if let digest = artifact?.sha256, !digest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
			sha256 = digest
		} else {
			let matchesVersion = artifact == nil || app.version == nil || app.version == artifact?.version
			sha256 = app.downloadURL == url && matchesVersion ? app.sha256 : nil
		}
		let github = SourcesViewModel.shared.sources.keys.contains { row in
			guard row.identifier == app.sourceIdentifier, let endpoint = row.sourceURL,
				  let source = GitHubSource(endpoint), source.id == app.sourceIdentifier else { return false }
			return app.id == source.id || app.id?.hasPrefix(source.id + "/") == true
		}
		let expectation = github ? (artifact?.sha256 ?? sha256).map { ImportExpectation(sha256: $0) } :
			ImportExpectation(bundleIdentifier: app.id, shortVersion: artifact?.version ?? app.version,
											buildVersion: artifact?.build, minimumOSVersion: artifact?.minOSVersion?.description,
											sha256: sha256)
		guard source == nil || source == app.sourceIdentifier else { return nil }
		let id = app.currentUniqueId + (url == app.currentDownloadUrl ? "" : Self._versionSuffix(url))
		let download = Download(id: id, url: url, appName: app.currentName, appDescription: app.localizedDescription, expectation: expectation)
		download.iconURL = app.iconURL
		download.origin = AppUpdateChecker.shared.origin(for: app, version: version?.version)
		download.action = action ?? .current
		return startDownload(download, privateSource: privateSource, acquisition: PublicCatalog.acquisition(app, url: url, version: version?.version, expectation: expectation)) {
			$0.id == download.id && $0.expectation == expectation && $0.action == download.action
		}
	}
}
