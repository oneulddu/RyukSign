//
//  DownloadManager+Delegates.swift
//  RyukSign
//

import Foundation
import Combine
import UIKit
import UserNotifications
import BackgroundTasks
import NimbleJSON

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
		guard let task = task as? URLSessionDownloadTask, let download = getDownloadTask(by: task) else { completionHandler(nil); return }
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		guard download.task === task, !download.isCancelled, !download.isPaused else { completionHandler(nil); return }
		var proposed = request
		if task.currentRequest?.url == response.url, let authorization = task.currentRequest?.value(forHTTPHeaderField: "Authorization") {
			proposed.setValue(authorization, forHTTPHeaderField: "Authorization")
		}
		if let next = DownloadTransport.redirected(from: response.url, to: proposed, attempt: download.premiumAttempt) {
			download.recordAssetHop(from: response.url, request: next, final: false)
			if next.value(forHTTPHeaderField: "ryukSignUUID") == nil { download.premiumAttempt = nil }
			forbidResume(for: download)
			completionHandler(next)
		} else {
			showUIErrorMessage(for: download, error: RepositoryError.invalidURL as NSError)
			cancelDownload(download)
			task.cancel()
			completionHandler(nil)
		}
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
					completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
		if let transfer = task as? URLSessionDownloadTask, let download = getDownloadTask(by: transfer) {
			download.lifecycle.withLock {
				if download.task === transfer { download.assetTrace?.recordChallenge(challenge.protectionSpace.authenticationMethod) }
			}
		}
		completionHandler(.performDefaultHandling, nil)
	}
	
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
		guard let download = getDownloadTask(by: downloadTask) ?? adopt(downloadTask) else { return }
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		guard download.task === downloadTask, !download.isPaused, !download.isCancelled else { return }
		download.flushProgress()
		if let generation = download.repositoryGeneration, generation != RepositoryProvider.generation {
			return cancelDownload(download)
		}
		if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
			if NBHTTPFailure(http).deniesAccess, let next = download.nextRequests {
				download.task = nil
				download.nextRequests = nil
				download.resumedRequests = next
				download.resumedReleaseLookup = nil
				if download.progress != 0 { download.progress = 0 }
				if download.bytesDownloaded != 0 { download.bytesDownloaded = 0 }
				if download.totalBytes != 0 { download.totalBytes = 0 }
				forbidResume(for: download)
				startTransfer(download)
				return
			}
		}
		if let failure = DownloadFailure(downloadTask.response, file: location, for: download.url) {
			return handleFailure(failure, for: download)
		}
		
		if isAppInBackground {
			let activeDownloads = downloads.filter { $0.progress > 0 && $0.progress < 1.0 && $0.id != download.id }
			if activeDownloads.isEmpty {
				UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["merged_download_progress"])
			}
		}
		
		do {
			let nightly = download.origin?.appID.map { GitHubSource.isNightly($0) } == true
			let destinationURL = try download.stageFile(
				at: location,
				suggestedFilename: nightly ? "artifact.zip" : downloadTask.response?.suggestedFilename
			)
			let final = (downloadTask.response as? HTTPURLResponse)?.url
			download.recordAssetHop(from: final, request: downloadTask.currentRequest, final: true)
			download.task = nil
			download.nextRequests = nil
			download.resumedRequests = nil
			download.resumedReleaseLookup = nil

			// ID-keyed so duplicates count correctly (drives the X/Y counter).
			finishedDownloadingIDs.insert(download.id)

			if downloadActivity != nil {
				let activeDownloads = downloads.filter {
					($0.progress > 0 && $0.progress < 1.0 && !$0.isPaused) ||
					($0.unpackageProgress > 0 && $0.unpackageProgress < 1.0)
				}
				forceNextProgressUpdate()
				updateLiveActivity(activeDownloads: activeDownloads)
			}

			try handlePackageFile(url: destinationURL, dl: download)
		} catch is CancellationError {
			return
		} catch {
			handleFailure(error, for: download)
		}
	}
	
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
		guard let download = getDownloadTask(by: downloadTask) else { return }
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		guard download.task === downloadTask, !download.isPaused, !download.isCancelled else { return }

		guard download.recordProgress(bytes: totalBytesWritten, expected: totalBytesExpectedToWrite) else { return }

		let activeDownloads = self.downloads.filter { $0.progress > 0 && $0.progress < 1.0 && !$0.isPaused }
		if !activeDownloads.isEmpty {
			if self.isAppInBackground {
				// Overlap assertions between progress publications.
				let taskID = UIApplication.shared.beginBackgroundTask {}

				if self.downloadActivity != nil {
					self.updateLiveActivity(activeDownloads: activeDownloads)
				} else {
					self.startLiveActivityIfNeeded()
				}

				DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
					if taskID != .invalid {
						UIApplication.shared.endBackgroundTask(taskID)
					}
				}
			} else {
				let now = Date()
				if now.timeIntervalSince(self.lastUpdateTime) >= self.updateThrottle {
					if self.downloadActivity != nil {
						self.updateLiveActivity(activeDownloads: activeDownloads)
					} else {
						self.startLiveActivityIfNeeded()
					}
				}
			}
		}
	}
	
	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		guard
			let error = error,
			let downloadTask = task as? URLSessionDownloadTask,
			let download = getDownloadTask(by: downloadTask)
		else {
			return
		}

		let nsError = error as NSError
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		guard download.task === task, !download.isCancelled else { return }
		if !download.isPaused { download.flushProgress() }

		// Cancelled — stash resume data and bail.
		if nsError.code == NSURLErrorCancelled {
			if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
				saveResumeData(resumeData, for: download, task: task)
			}
			return
		}

		guard !download.isPaused else { return }
		if pauseForNetworkError(error, download: download) {
			if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
				saveResumeData(resumeData, for: download, task: task)
			}

			DispatchQueue.main.async {
				let activeDownloads = self.downloads.filter {
					($0.progress > 0 && $0.progress < 1.0) ||
					($0.unpackageProgress > 0 && $0.unpackageProgress < 1.0)
				}

				if self.downloadActivity != nil && !activeDownloads.isEmpty {
					self.forceNextProgressUpdate()
					self.updateLiveActivityWithPausedState(activeDownloads: activeDownloads)
				}
			}

			return
		}

		handleFailure(error, for: download)
	}

	func handleFailure(_ error: Error, for download: Download) {
		let failure = error as? DownloadFailure ?? (error as? NBHTTPFailure).map { DownloadFailure($0, for: download.url) }
			?? DownloadFailure(error as NSError, for: download.url)
		if let failure, let delay = failure.delay(after: download.retries) {
			forbidResume(for: download)
			download.bytesDownloaded = 0
			download.totalBytes = 0
			download.progress = 0
			return retry(download, in: delay, note: failure.note)
		}
		let issue: Error = failure ?? RepositoryRequests.Failure(cause: error, rejections: [])
		record(download, outcome: .failed, error: issue)
		if isAppInBackground {
			sendCompletionNotification(for: download, status: failure?.localizedDescription ?? .localized("Download failed"), alert: .problem)
		} else {
			showUIErrorMessage(for: download, error: issue as NSError)
		}
		cancelDownload(download)
	}

	private func retry(_ download: Download, in delay: TimeInterval, note: String) {
		download.note = note
		download.isPaused = true
		download.isActive = false
		download.retries += 1
		download.preparation = Task { @MainActor [task = download.task] in
			do { try await Task.sleep(for: .seconds(delay)) } catch { return }
			download.lifecycle.withLock {
				guard !Task.isCancelled, !download.isCancelled, download.isPaused, !download.isPausedByUser,
					  download.task === task, downloads.contains(where: { $0 === download }) else { return }
				resumeDownload(download, isRetry: true)
			}
		}
	}
	
	func pauseForNetworkError(_ error: Error, download: Download) -> Bool {
		guard let network = error as? URLError,
			  [.networkConnectionLost, .notConnectedToInternet, .timedOut, .dnsLookupFailed].contains(network.code)
			  || (download.bytesDownloaded > 0 && [.cannotFindHost, .cannotConnectToHost].contains(network.code)) else { return false }
		if download.bytesDownloaded > download.bytesWhenLost {
			download.retries = 0
			download.bytesWhenLost = download.bytesDownloaded
		}
		if download.retries < 5 {
			let delay = pow(2.0, Double(download.retries))
			retry(download, in: delay, note: .localized("Connection lost, resuming…"))
			return true
		}
		download.note = nil
		download.isPaused = true
		download.isActive = false
		sendSystemNotification(title: .localized("Download paused"), body: .localized("%@ will resume when you reopen the app", arguments: download.fileName),
							   identifier: "pause_\(download.id)")
		return true
	}

	func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
		DispatchQueue.main.async {
			self.hasDeliveredBackgroundEvents = true
			self.finishBackgroundEvents()
		}
	}
}

// MARK: - UNUserNotificationCenterDelegate

extension DownloadManager: UNUserNotificationCenterDelegate {
	func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
		completionHandler(LocalIntent.isScopeAlert(notification.request.identifier) ? [] : [.banner, .sound, .badge])
	}
	
	func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
		if response.actionIdentifier == UNNotificationDefaultActionIdentifier, let intent = LocalIntent.alert(response.notification.request.identifier) {
			Task { @MainActor in LocalNavigation.shared.enqueue(intent) }
		}
		completionHandler()
	}
}
