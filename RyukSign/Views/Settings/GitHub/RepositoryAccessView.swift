import SwiftUI

struct RepositoryAccessView: View {
	@StateObject private var gitHubStatus = GitHubAccountStatus()

	var body: some View {
		Form {
			ForEach(RepositoryProvider.allCases, id: \.self) { provider in
				TokenSection(provider: provider)
				if provider == .github { GitHubStatusSection(status: gitHubStatus) }
			}
		}
		.navigationTitle("Repository Access")
		.task { await gitHubStatus.refresh() }
		.refreshable { await gitHubStatus.refresh() }
		.onReceive(NotificationCenter.default.publisher(for: RepositoryProvider.didChange)) { note in
			guard note.object as? RepositoryProvider == .github else { return }
			Task { await gitHubStatus.refresh() }
		}
	}

	private struct GitHubStatusSection: View {
		@ObservedObject var status: GitHubAccountStatus

		var body: some View {
			Section {
				switch status.state {
				case .checking:
					HStack(spacing: 10) {
						ProgressView()
						Text(String.localized("Checking GitHub…")).foregroundStyle(.secondary)
					}
				case .notConfigured(let quota):
					Label(String.localized("No GitHub token configured"), systemImage: "person.crop.circle.badge.questionmark")
					if let quota { quotaRows(quota) }
				case .connected(let login, let quota):
					Label(login, systemImage: "person.crop.circle.fill")
					quotaRows(quota)
				case .rateLimited(let reset):
					Label(String.localized("GitHub rate limit reached"), systemImage: "hourglass").foregroundStyle(.orange)
					if let reset {
						LabeledContent(String.localized("Resets At")) { Text(reset, style: .time) }
					}
				case .denied:
					Label(String.localized("GitHub rejected the saved token. Replace it with a valid token."), systemImage: "lock.slash")
						.foregroundStyle(.red)
				case .failed(let message):
					Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
				}
				Button {
					Task { await status.refresh() }
				} label: {
					Label(String.localized("Check Again"), systemImage: "arrow.clockwise")
				}
				.disabled(status.state == .checking)
			} header: {
				Text(String.localized("GitHub Status"))
			} footer: {
				Text(String.localized("Checked directly with api.github.com. Checking the quota does not use it."))
			}
		}

		@ViewBuilder
		private func quotaRows(_ quota: GitHubAccountStatus.Quota) -> some View {
			LabeledContent(String.localized("Remaining Requests")) {
				Text(verbatim: "\(quota.remaining.formatted()) / \(quota.limit.formatted())").monospacedDigit()
			}
			LabeledContent(String.localized("Resets At")) { Text(quota.reset, style: .time) }
		}
	}

	private struct TokenSection: View {
		let provider: RepositoryProvider
		@State private var input = ""
		@State private var saved = false
		@State private var issue: String?

		var body: some View {
			Section {
				SecureField(saved ? "New personal access token" : "Personal access token", text: $input)
					.autocorrectionDisabled().textInputAutocapitalization(.never)
				Button(saved ? "Replace Token" : "Save Token") { update(input.trimmingCharacters(in: .whitespacesAndNewlines)) }
					.disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
				if saved { Button("Remove Token", role: .destructive) { update(nil) } }
				Link(destination: provider.tokenCreationURL) {
					Label(String.localized("Create a Token on %@", arguments: provider.rawValue), systemImage: "arrow.up.right.square")
				}
			} header: { Text(provider.rawValue) } footer: {
				if let issue { Text(verbatim: issue) } else { Text(provider == .github ? LocalizedStringKey("Use a fine-grained token with read-only Contents access to your repositories. Stored only in this device’s Keychain.") : "Use a gitlab.com token with read_api access. Stored only in this device’s Keychain.") }
			}.onAppear { saved = provider.token != nil }
		}

		private func update(_ token: String?) {
			do {
				try provider.setToken(token)
				input = ""
				saved = token != nil
				issue = nil
			} catch { issue = error.localizedDescription }
		}
	}
}

private extension RepositoryProvider {
	var tokenCreationURL: URL {
		switch self {
		case .github: URL(string: "https://github.com/settings/tokens")!
		case .gitlab: URL(string: "https://gitlab.com/-/user_settings/personal_access_tokens")!
		}
	}
}
