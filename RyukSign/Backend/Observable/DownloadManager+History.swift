//
//  DownloadManager+History.swift
//  RyukSign
//
//  Created by Ryuk on 01.12.2026.
//

import Foundation

extension DownloadManager {
	static let recentLimit = 10
	static let keepRecentKey = "Feather.keepRecentDownloads"

	var failedDownloads: [DownloadRecord] {
		recent.filter(\.failed)
	}

	func record(_ download: Download, outcome: DownloadRecord.Outcome, error: Error? = nil, app: AppInfoPresentable? = nil) {
		DownloadHistory.shared.settle(download.id)
		recent.removeAll { $0.downloadID == download.id }
		guard outcome == .failed || UserDefaults.standard.bool(forKey: Self.keepRecentKey) else { return }

		var record = _record(of: download, outcome: outcome, app: app)
		record.error = error?.localizedDescription
		record.libraryUUID = app?.uuid
		recent = [record] + recent.prefix(Self.recentLimit - 1)
		let github = download.origin?.appID?.hasPrefix("github.com/") == true
		DownloadHistory.shared.add(record, icon: github ? nil : app.flatMap(Storage.shared.getAppDirectory(for:)))
	}

	/// Kept on disk, so downloads that were cut off show up as interrupted next time
	func saveUnfinished() {
		DownloadHistory.shared.saveUnfinished(downloads.filter { !$0.onlyArchiving }.map { _record(of: $0, outcome: .failed) })
	}

	private func _record(of download: Download, outcome: DownloadRecord.Outcome, app: AppInfoPresentable? = nil) -> DownloadRecord {
		DownloadRecord(
			downloadID: download.id,
			url: download.url,
			fileName: app?.name ?? download.fileName,
			appDescription: download.appDescription,
			origin: download.origin,
			action: download.action,
			onlyArchiving: download.onlyArchiving,
			outcome: outcome,
			byteCount: max(download.totalBytes, download.bytesDownloaded),
			sourceName: download.origin?.source.flatMap { id in Storage.shared.getSources().first { $0.identifier == id }?.name },
			iconURL: download.iconURL,
			expectation: download.expectation
		)
	}

	/// Retries a failed download or downloads a finished one again
	func restart(_ record: DownloadRecord) {
		if record.failed { removeRecord(record) }

		if record.onlyArchiving {
			startArchive(from: record.url, id: record.downloadID, appName: record.fileName)
		} else {
			let download = startDownload(from: record.url, id: record.downloadID, appName: record.fileName, appDescription: record.appDescription, privateSource: record.origin?.source != nil, origin: record.origin, expectation: record.expectation)
			download.action = record.action
			download.iconURL = record.iconURL
		}
	}

	// MARK: Background downloads

	func adoptBackgroundTasks() {
		_backgroundSession.getAllTasks { tasks in
			DispatchQueue.main.async {
				for case let task as URLSessionDownloadTask in tasks where task.state == .running { self.adopt(task) }
			}
		}
	}

	@discardableResult
	func adopt(_ task: URLSessionDownloadTask) -> Download? {
		guard let record = _interruptedRecord(of: task), getDownloadIndex(by: record.downloadID) == nil else { return nil }

		let download = Download(id: record.downloadID, url: record.url, appName: record.fileName, appDescription: record.appDescription, expectation: record.expectation)
		download.origin = record.origin
		download.action = record.action
		download.iconURL = record.iconURL
		download.task = task
		download.isActive = true

		recent.removeAll { $0.downloadID == record.downloadID }
		DownloadHistory.shared.settle(record.downloadID)
		objectWillChange.send()
		downloads.append(download)
		startProgressTimer()
		return download
	}

	private func _interruptedRecord(of task: URLSessionDownloadTask) -> DownloadRecord? {
		task.taskDescription.flatMap { id in _interrupted.first { $0.downloadID == id } }
	}

	private var _interrupted: [DownloadRecord] {
		let left = Set(DownloadHistory.shared.records.map(\.id))
		return DownloadHistory.shared.interrupted.filter { left.contains($0.id) }
	}

	/// iOS suspends the app after this, so imports have to be done first
	func finishBackgroundEvents(force: Bool = false) {
		guard hasDeliveredBackgroundEvents, force || processingDownloads.isEmpty else { return }
		hasDeliveredBackgroundEvents = false
		backgroundCompletionHandler?()
		backgroundCompletionHandler = nil
	}

	/// The app may have been closed while everything was paused
	func resumeFromLiveActivity() {
		if downloads.isEmpty { _interrupted.filter(\.canRetry).forEach(restart) }
		resumeAllDownloads()
	}

	func removeRecord(_ record: DownloadRecord) {
		dismissRecent([record])
		DownloadHistory.shared.remove([record])
	}

	/// Takes them off the floating list only, the history keeps them
	func dismissRecent(_ records: [DownloadRecord]) {
		let ids = Set(records.map(\.id))
		recent.removeAll { ids.contains($0.id) }
	}

	func clearRecent() {
		recent.removeAll()
	}

	func clearFinished() {
		recent.removeAll { !$0.failed }
		DownloadHistory.shared.remove(DownloadHistory.shared.records.filter { !$0.failed })
	}
}
