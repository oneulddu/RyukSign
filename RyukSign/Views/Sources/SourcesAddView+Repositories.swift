//
//  SourcesAddView+Repositories.swift
//  RyukSign
//

import SwiftUI
import NimbleViews
import AltSourceKit
import OSLog
import UIKit.UIImpactFeedbackGenerator

extension SourcesAddView {
	// MARK: - Fetch Ryuk Repos List
	func _fetchRyukReposList() async {
		await MainActor.run {
			ryukReposFetchError = nil
		}

		do {
			let (data, response) = try await URLSession.shared.data(from: RyukSignAPI.reposListURL)

			guard let httpResponse = response as? HTTPURLResponse,
				httpResponse.statusCode == 200 else {
				await MainActor.run {
					ryukReposFetchError = .localized("Failed to fetch repository list. Server returned an error.")
					Logger.misc.error("Failed to fetch Ryuk repos: Invalid response")
				}
				return
			}

			let raw = try JSONSerialization.jsonObject(with: data, options: [])

			guard let strings = raw as? [String] else {
				await MainActor.run {
					ryukReposFetchError = .localized("Unexpected JSON format in repos.json")
				}
				return
			}

			let urls = strings.compactMap { URL(string: $0) }

			await MainActor.run {
				ryukRepos = urls
				ryukReposCount = urls.count
				ryukReposFetchError = nil
				Logger.misc.info("Successfully fetched \(urls.count) Ryuk repos")
			}

		} catch {
			await MainActor.run {
				if (error as NSError).code == NSURLErrorNotConnectedToInternet ||
					(error as NSError).code == NSURLErrorTimedOut ||
					(error as NSError).code == NSURLErrorNetworkConnectionLost {
					ryukReposFetchError = .localized("No internet connection. Please check your network and try again.")
				} else {
					ryukReposFetchError = .localized("Failed to load repositories: %@", arguments: error.localizedDescription)
				}
				ryukReposCount = 0
				Logger.misc.error("Failed to fetch Ryuk repos: \(error.localizedDescription)")
			}
		}
	}

	// MARK: - Ryuk Repos Handler
	func _addRyukRepos() {
		guard !ryukRepos.isEmpty else {
			_isAddingRyukRepos = false
			Toast.error(.localized("No Ryuk repositories available"), duration: .sticky)
			return
		}

		Task {
			let fetched = await FR.fetchRepositories(from: ryukRepos)
			await MainActor.run {
				let dict = Dictionary(fetched.filter(\.isCurrent).map { ($0.url, $0.data) }, uniquingKeysWith: { first, _ in first })
				if dict.isEmpty {
					_isAddingRyukRepos = false
					Toast.error(.localized("Failed to fetch repository data. Please check your connection and try again."), duration: .sticky)
				} else {
					_isAddingRyukRepos = false
					do {
						try Storage.shared.addSources(repos: dict)
						Toast.success("Successfully added \(dict.count) Ryuk repositories")
						_refreshFilteredRecommendedSourcesData()
						dismiss()
					} catch { Toast.error(error.localizedDescription, duration: .sticky) }
				}
			}
		}
	}

	func _fetchRecommendedRepositories() async {
		let fetched = await FR.fetchRepositories(from: recommendedSources)
		await MainActor.run {
			recommendedSourcesData = fetched.filter(\.isCurrent)
			_refreshFilteredRecommendedSourcesData()
		}
	}

	func _fetchImportedRepositories(
		_ code: String?,
		completion: @escaping (Result<Int, Error>) -> Void
	) {
		guard let code else {
			completion(.success(0))
			return
		}

		let handler = ASDeobfuscator(with: code)
		let repoUrls = handler.decode().compactMap { URL(string: $0) }
		do { try repoUrls.forEach(RepositoryProvider.validateSource) }
		catch { completion(.failure(error)); return }
		guard !repoUrls.isEmpty else {
			completion(.success(0))
			return
		}

		Task {
			let fetched = await FR.fetchRepositories(from: repoUrls)

			await MainActor.run {
				let dict = Dictionary(fetched.filter(\.isCurrent).map { ($0.url, $0.data) }, uniquingKeysWith: { first, _ in first })
				if dict.isEmpty {
					completion(.success(0))
				} else {
					do { try Storage.shared.addSources(repos: dict); completion(.success(dict.count)) }
					catch { completion(.failure(error)) }
				}
			}
		}
	}

	// MARK: - Premium RyukSign API

	func _redeemPremium() {
		PremiumPrompt.redeem { _ in
			_refreshFilteredRecommendedSourcesData()
			dismiss()
		}
	}

	func _restorePremium() {
		guard RyukSignAPI.hasStoredPremiumButNotLocal || RyukSignAPI.getSavedPremiumURLs() != nil || RyukSignAPI.isPremium else {
			do { try RyukSignAPI.clearPremiumIdentity() }
			catch { PremiumPrompt.showError(error); return }
			_redeemPremium()
			return
		}

		Task {
			do {
				let count = try await PremiumManager.shared.restore()
				Toast.success(.localized("Restored %lld premium repositories", arguments: count))
				_refreshFilteredRecommendedSourcesData()
			} catch {
				PremiumPrompt.showError(error)
			}
		}
	}

	func _resetPremium() {
		do { try PremiumManager.shared.reset() }
		catch { PremiumPrompt.showError(error); return }
		Toast.success(.localized("Premium activation has been reset"))
		_refreshFilteredRecommendedSourcesData()
	}
}
