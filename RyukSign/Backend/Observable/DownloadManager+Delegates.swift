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
		if let next = DownloadTransport.redirected(from: response.url, to: request, attempt: download.premiumAttempt) {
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
		if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
			if NBHTTPFailure(http).permitsAnonymousAttempt, let next = download.nextRequests {
				download.task = nil
				download.nextRequests = nil
				download.resumedRequests = next
				download.resumedReleaseLookup = nil
				download.progress = 0
				download.bytesDownloaded = 0
				download.totalBytes = 0
				forbidResume(for: download)
				startTransfer(download)
				return
			}
			record(download, outcome: .failed, error: RepositoryError.http(http.statusCode))
			showUIErrorMessage(for: download, error: RepositoryError.http(http.statusCode) as NSError)
			cancelDownload(download)
			return
		}
		
		if isAppInBackground {
			let activeDownloads = downloads.filter { $0.progress > 0 && $0.progress < 1.0 && $0.id != download.id }
			if activeDownloads.isEmpty {
				UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["merged_download_progress"])
			}
		}
		
		do {
			let destinationURL = try download.stageFile(
				at: location,
				suggestedFilename: downloadTask.response?.suggestedFilename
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
			record(download, outcome: .failed, error: error)
			closeResumeData(for: download)
			if isAppInBackground {
				sendCompletionNotification(for: download, status: .localized("Download failed"), alert: .problem)
			}
			
			cancelDownload(download)
		}
	}
	
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
		guard let download = getDownloadTask(by: downloadTask) else { return }
		download.lifecycle.lock()
		defer { download.lifecycle.unlock() }
		guard download.task === downloadTask, !download.isPaused, !download.isCancelled else { return }

		download.bytesDownloaded = totalBytesWritten

		if totalBytesExpectedToWrite > 0 {
			download.totalBytes = totalBytesExpectedToWrite
			download.progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
		} else if download.totalBytes > 0 {
			// Server returned 0; fall back to the last known total.
			download.progress = Double(totalBytesWritten) / Double(download.totalBytes)
		}

		let activeDownloads = self.downloads.filter { $0.progress > 0 && $0.progress < 1.0 && !$0.isPaused }
		if !activeDownloads.isEmpty {
			if self.isAppInBackground {
				// Fresh runtime assertion per chunk keeps the download and Live Activity alive in the background.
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

		// Cancelled — stash resume data and bail.
		if nsError.code == NSURLErrorCancelled {
			if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
				saveResumeData(resumeData, for: download, task: task)
			}
			return
		}

		// Recoverable network errors — pause for retry instead of failing.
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

		// Non-resumable server/connection failures — cancel the download.
		record(download, outcome: .failed, error: error)
		download.task = nil
		closeResumeData(for: download)
		if nsError.code == NSURLErrorCannotFindHost ||
		   nsError.code == NSURLErrorCannotConnectToHost ||
		   nsError.code == NSURLErrorBadURL ||
		   nsError.code == NSURLErrorUnsupportedURL ||
		   nsError.code == NSURLErrorResourceUnavailable ||
		   nsError.code == NSURLErrorFileDoesNotExist ||
		   nsError.code == NSURLErrorNoPermissionsToReadFile {
			if isAppInBackground {
				sendCompletionNotification(for: download, status: .localized("Download failed - cannot connect to server"), alert: .problem)
			} else {
				showUIErrorMessage(for: download, error: nsError)
			}

			download.isActive = false

			DispatchQueue.main.async {
				self.allActivityDownloads.removeValue(forKey: download.id)
				self.finishedDownloadingIDs.remove(download.id)

				if let index = self.downloads.firstIndex(where: { $0 === download }) {
					self.downloads.remove(at: index)
				}

				let remainingActiveDownloads = self.downloads.filter {
					($0.progress > 0 && $0.progress < 1.0 && !$0.isPaused) ||
					($0.unpackageProgress > 0 && $0.unpackageProgress < 1.0)
				}

				if !remainingActiveDownloads.isEmpty && self.downloadActivity != nil {
					self.forceNextProgressUpdate()
					self.updateLiveActivity(activeDownloads: remainingActiveDownloads)
				} else {
					self.dismissLiveActivityImmediately()
				}
			}

			return
		}

		// Any other non-recoverable error — drop the download.
		if isAppInBackground {
			sendCompletionNotification(for: download, status: .localized("Download failed"), alert: .problem)
		} else {
			showUIErrorMessage(for: download, error: nsError)
		}

			download.isActive = false

			DispatchQueue.main.async {
				self.allActivityDownloads.removeValue(forKey: download.id)
				self.finishedDownloadingIDs.remove(download.id)

				if let index = self.downloads.firstIndex(where: { $0 === download }) {
					self.downloads.remove(at: index)
				}

				let remainingActiveDownloads = self.downloads.filter {
					($0.progress > 0 && $0.progress < 1.0 && !$0.isPaused) ||
					($0.unpackageProgress > 0 && $0.unpackageProgress < 1.0)
				}

				if !remainingActiveDownloads.isEmpty && self.downloadActivity != nil {
					self.forceNextProgressUpdate()
					self.updateLiveActivity(activeDownloads: remainingActiveDownloads)
				} else {
					self.dismissLiveActivityImmediately()
				}
			}
	}
	
	func pauseForNetworkError(_ error: Error, download: Download) -> Bool {
		guard let network = error as? URLError,
			  [.networkConnectionLost, .notConnectedToInternet, .timedOut, .dnsLookupFailed].contains(network.code) else { return false }
		download.isPaused = true
		download.isActive = false
		sendSystemNotification(title: "Download paused", body: "\(download.fileName) - will resume when you reopen the app",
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
