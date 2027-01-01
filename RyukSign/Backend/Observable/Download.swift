//
//  Download.swift
//  RyukSign
//

import Foundation
import Combine
import UIKit
import UserNotifications
import BackgroundTasks

class Download: Identifiable, @unchecked Sendable {
	@Published var progress: Double = 0.0
	@Published var bytesDownloaded: Int64 = 0
	@Published var totalBytes: Int64 = 0
	@Published var unpackageProgress: Double = 0.0
	@Published var isActive: Bool = false
	@Published var isPaused: Bool = false
	@Published var isImporting: Bool = false
	@Published var isSigning: Bool = false
	@Published var note: String?

	/// Network drops resume on their own, this one waits for the user
	var isPausedByUser = false
	var retries = 0
	var repositoryGeneration: UUID?
	/// Getting further than this makes the next lost connection a new one
	var bytesWhenLost: Int64 = 0

	var phase: DownloadPhase {
		if isSigning { return .signing }
		if isImporting { return .importing }
		if unpackageProgress >= 1.0 { return .completed }
		if onlyArchiving || progress >= 1.0 { return .importing }
		if isPaused { return .paused }
		return (isActive || progress > 0) ? .downloading : .queued
	}

	var phaseProgress: Double {
		switch phase {
		case .queued: return 0
		case .downloading, .paused: return progress
		case .importing: return unpackageProgress
		case .signing, .installing, .completed: return 1
		}
	}

	var task: URLSessionDownloadTask?
	let resumeID = UUID()
	var nextRequests: RepositoryRequests?
	var premiumAttempt: PremiumAuthority.AttemptKind?
	var assetTrace: CatalogRedirectTrace?
	var completedAssetPath: [URL]?
	func recordAssetHop(from response: URL?, request: URLRequest?, final: Bool) {
		guard let assetTrace else { return }
		assetTrace.recordHop(from: response, request: request)
		guard let path = assetTrace.anonymousPath(endingAt: final ? response : request?.url),
			  (try? PublicCatalog.committed().publicPath(path)) == true else {
			self.assetTrace = nil
			acquisition = nil
			return
		}
		if final {
			completedAssetPath = path
			self.assetTrace = nil
		}
	}
	var resumedRequests: RepositoryRequests?
	var resumedReleaseLookup: RepositoryRequests?
	var freshOnResume = false
	var browserDownloadURL: URL?
	var resumeClosed = false
	var preparation: Task<Void, Never>?
	var pendingFileURL: URL?
	private var pendingProgress: (bytes: Int64, total: Int64)?
	private var lastProgressUptime: TimeInterval?

	func resetProgressThrottle() {
		pendingProgress = nil
		lastProgressUptime = nil
	}

	func recordProgress(bytes: Int64, expected: Int64) -> Bool {
		let total = expected > 0 ? expected : (pendingProgress?.total ?? totalBytes)
		pendingProgress = (bytes, total)
		let now = ProcessInfo.processInfo.systemUptime
		if let lastProgressUptime, now - lastProgressUptime < 1.0 / 12 {
			// `phase` refuses a pause once everything arrived, so that step is never held back.
			let completes = bytes >= total && bytesDownloaded < total
			guard total > 0, completes || abs(Double(bytes) - Double(bytesDownloaded)) >= Double(total) / 100 else { return false }
		}
		return flushProgress(now: now)
	}

	@discardableResult
	func flushProgress(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
		guard let pendingProgress else { return false }
		self.pendingProgress = nil
		let (bytes, total) = pendingProgress
		guard bytes != bytesDownloaded || total != totalBytes else { return false }
		lastProgressUptime = now
		if bytesDownloaded != bytes { bytesDownloaded = bytes }
		if totalBytes != total { totalBytes = total }
		if total > 0 {
			let fraction = Double(bytes) / Double(total)
			if progress != fraction { progress = fraction }
		}
		return true
	}

	/// Owned by this Download instance, so same-named downloads never replace each other.
	let stagingDirectory = FileManager.default.downloadStaging
		.appendingPathComponent(UUID().uuidString, isDirectory: true)
	let lifecycle = NSRecursiveLock()
	var importTask: Task<Void, Never>?
	var verificationExplanationPresented = false
	var sharedCopyCleanup: (() -> Void)?
	private var cancelled = false
	var isCancelled: Bool {
		get { lifecycle.withLock { cancelled } }
		set { lifecycle.withLock { cancelled = newValue } }
	}
	
	let id: String
	let expectation: ImportExpectation?
	let url: URL
	let fileName: String
	let onlyArchiving: Bool
	let appDescription: String?
	var origin: AppOrigin?
	private var _acquisition: PublicAcquisition?
	var acquisition: PublicAcquisition? {
		get { lifecycle.withLock { _acquisition } }
		set { lifecycle.withLock { _acquisition = newValue } }
	}
	var action: AutoSignManager.Action?
	var iconURL: URL?

	var canPause: Bool {
		!onlyArchiving && (phase == .downloading || phase == .queued)
	}

	var isManual: Bool {
		id.contains("FeatherManualDownload")
	}

	var sourceAppID: String { DownloadManager.sourceAppID(of: id, url: url) }

	var libraryOrigin: AppOrigin? {
		guard !onlyArchiving, !url.isFileURL else { return origin }
		var resolved = origin ?? AppOrigin(source: nil, appID: nil, name: nil, version: nil)
		resolved.downloadURL = url
		resolved.expectation = expectation
		return resolved
	}

	init(
		id: String,
		url: URL,
		onlyArchiving: Bool = false,
		appName: String? = nil,
		appDescription: String? = nil,
		expectation: ImportExpectation? = nil
	) {
		self.id = id
		self.expectation = expectation
		self.url = url
		self.onlyArchiving = onlyArchiving
		let name = appName ?? url.lastPathComponent
		self.fileName = [".ipa", ".tipa"].first(where: name.lowercased().hasSuffix).map { String(name.dropLast($0.count)) } ?? name
		self.appDescription = appDescription
	}

	/// Moves a finished URLSession file into this download's own staging directory (from KorSign).
	func stageFile(at location: URL, suggestedFilename: String?) throws -> URL {
		// A delegate may already hold this owner after Stop All removes it.
		lifecycle.lock()
		defer { lifecycle.unlock() }
		guard !cancelled else { throw CancellationError() }
		let fm = FileManager.default
		let name = ((suggestedFilename ?? fileName).replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
		let safeName = name.isEmpty || name == "." || name == ".." ? "download.ipa" : name
		let destination = stagingDirectory.appendingPathComponent(safeName)
		try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
		try fm.moveItem(at: location, to: destination)
		return destination
	}

	/// Imports copy the staged file first, so it is no longer needed once they end.
	func removeStagedFiles() {
		lifecycle.withLock {
			sharedCopyCleanup?()
			sharedCopyCleanup = nil
			try? FileManager.default.removeItem(at: stagingDirectory)
		}
	}

	func beginImport() {
		isImporting = true
		unpackageProgress = 0.05
	}

	func endImport() {
		isImporting = false
		pendingFileURL = nil
	}

	func pause() {
		DownloadManager.shared.pauseDownload(self)
	}

	func resume() {
		DownloadManager.shared.resumeDownload(self)
	}
}

struct DownloadProgressSummary: Equatable {
	let phase: DownloadPhase
	let progress: Double
	let downloadingCount: Int
	let pausedCount: Int
	let importingCount: Int
	let signingCount: Int
	/// Only files from the device, nothing is downloaded
	let isLocal: Bool

	init(_ downloads: [Download]) {
		let byPhase = Dictionary(grouping: downloads, by: \.phase)
		let pending = (byPhase[.downloading] ?? []) + (byPhase[.queued] ?? []) + (byPhase[.paused] ?? [])
		let importing = byPhase[.importing] ?? []
		let signing = byPhase[.signing] ?? []

		downloadingCount = byPhase[.downloading]?.count ?? 0
		pausedCount = byPhase[.paused]?.count ?? 0
		importingCount = importing.count
		signingCount = signing.count
		isLocal = downloads.allSatisfy(\.onlyArchiving)

		if !pending.isEmpty {
			phase = downloadingCount == 0 && pausedCount > 0 ? .paused : .downloading
			let expected = pending.reduce(Int64(0)) { $0 + $1.totalBytes }
			if expected > 0 {
				let received = pending.reduce(Int64(0)) { $0 + $1.bytesDownloaded }
				progress = min(1, Double(received) / Double(expected))
			} else {
				progress = Self.average(pending.map(\.phaseProgress))
			}
		} else if !importing.isEmpty || !signing.isEmpty {
			phase = importing.isEmpty ? .signing : .importing
			progress = Self.average((importing + signing).map(\.phaseProgress))
		} else {
			phase = downloads.isEmpty ? .queued : .completed
			progress = downloads.isEmpty ? 0 : 1
		}
	}

	private static func average(_ values: [Double]) -> Double {
		guard !values.isEmpty else { return 0 }
		return values.reduce(0, +) / Double(values.count)
	}
}
