//
//  GitHubTokens.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import Combine

@MainActor
final class GitHubTokens: ObservableObject {
	static let shared = GitHubTokens()

	@Published private var credentials = GitHubCredentials()
	private var observer: AnyCancellable?
	var all: [GitHubToken] { credentials.tokens }
	var sources: [String: UUID] { credentials.sources }

	private init() {
		refresh()
		observer = NotificationCenter.default.publisher(for: RepositoryProvider.didChange).sink { [weak self] _ in
			self?.refresh()
		}
	}

	func refresh() {
		do { credentials = try RepositoryProvider.gitHubCredentials() }
		catch { Toast.error(error.localizedDescription) }
	}

	// MARK: Changes

	func add(_ token: GitHubToken) throws {
		try RepositoryProvider.editGitHub { $0.tokens.append(token) }
	}

	func rename(_ token: GitHubToken, to name: String) {
		edit { credentials in
			if let index = credentials.tokens.firstIndex(where: { $0.id == token.id }) {
				credentials.tokens[index].name = name
			}
		}
	}

	func makeDefault(_ token: GitHubToken) {
		edit { credentials in
			if let index = credentials.tokens.firstIndex(where: { $0.id == token.id }) {
				let selected = credentials.tokens.remove(at: index)
				credentials.tokens.insert(selected, at: 0)
			}
		}
	}

	func remove(_ token: GitHubToken) {
		edit { credentials in
			credentials.sources = credentials.sources.filter { $0.value != token.id }
			credentials.tokens.removeAll { $0.id == token.id }
		}
	}

	func use(_ token: UUID?, for source: String) {
		edit { $0.sources[source] = token }
	}

	private func edit(_ change: (inout GitHubCredentials) -> Void) {
		do { try RepositoryProvider.editGitHub(change) }
		catch { Toast.error(error.localizedDescription) }
	}
}
