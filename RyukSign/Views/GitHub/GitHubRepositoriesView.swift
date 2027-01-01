import SwiftUI
import UIKit

struct GitHubRepositoriesView: View {
	@ObservedObject private var store = GitHubSources.shared
	@State private var input = ""
	@State private var issue: String?

	var body: some View {
		List {
			Section {
				TextField("owner/repository or GitHub URL", text: $input)
					.autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.URL)
				Button {
					if let text = UIPasteboard.general.string { input = text.trimmingCharacters(in: .whitespacesAndNewlines) }
				} label: {
					Label(String.localized("Paste"), systemImage: "doc.on.clipboard")
				}
				Button("Add Repository") {
					do {
						let repo = try GitHubRepository(input)
						try store.add(repo)
						input = ""
						issue = nil
					} catch { issue = error.localizedDescription }
				}.disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
				if let issue { Text(issue).foregroundStyle(.red) }
			} footer: { Text("Open a saved repository to browse releases. For private repositories, add a token in Settings → Repository Access.") }
			Section("Saved Repositories") {
				ForEach(store.repositories) { GitHubRepositoryRow(repo: $0) }
			}
			Section {
				NavigationLink { RepositoryAccessView() } label: { Label(String.localized("Repository Access"), systemImage: "key") }
			}
		}.navigationTitle("GitHub Repositories")
	}
}

extension GitHubRepository {
	var webURL: URL { URL(string: source)! }

	/// GitHub lists releases newest first, so this is the newest stable release that ships an installable asset.
	static func latestStable(in releases: [GitHubRelease]?) -> GitHubRelease? {
		releases?.first { !$0.prerelease }
	}
}

struct GitHubRepositoryRow: View {
	let repo: GitHubRepository

	var body: some View {
		NavigationLink { GitHubReleasesView(repo: repo) } label: { GitHubRepositoryLabel(repo: repo) }
			.swipeActions { Button("Remove", role: .destructive) { GitHubSources.shared.remove(repo) } }
			.contextMenu {
				GitHubRepositoryLinkActions(repo: repo)
				Divider()
				Button(role: .destructive) { GitHubSources.shared.remove(repo) } label: { Label("Remove", systemImage: "trash") }
			}
	}
}

struct GitHubRepositoryLabel: View {
	let repo: GitHubRepository
	@ObservedObject private var store = GitHubSources.shared

	var body: some View {
		HStack(spacing: 12) {
			GitHubMarkIcon(size: 36)
			VStack(alignment: .leading, spacing: 2) {
				Text(repo.id).lineLimit(1)
				HStack(spacing: 4) {
					if store.errors[repo] != nil { Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange) }
					Text(subtitle).lineLimit(1)
				}
				.font(.caption)
				.foregroundColor(.secondary)
			}
		}
	}

	private var subtitle: String {
		if let latest = GitHubRepository.latestStable(in: store.releases[repo]) {
			return .localized("Latest: %@", arguments: latest.tag_name)
		}
		if store.errors[repo] != nil { return .localized("Could not load releases") }
		return "github.com/" + repo.id
	}
}

struct GitHubRepositoryLinkActions: View {
	let repo: GitHubRepository

	var body: some View {
		Button { UIApplication.shared.open(repo.webURL) } label: { Label(String.localized("Open in GitHub"), systemImage: "safari") }
		Button { UIPasteboard.general.string = repo.webURL.absoluteString } label: { Label(String.localized("Copy Link"), systemImage: "doc.on.doc") }
	}
}

private struct GitHubMarkIcon: View {
	let size: CGFloat

	var body: some View {
		Image("GitHubMark")
			.renderingMode(.template)
			.resizable()
			.scaledToFit()
			.padding(size / 4)
			.frame(width: size, height: size)
			.foregroundStyle(.secondary)
			.background(Color(.quaternarySystemFill))
			.clipShape(RoundedRectangle(cornerRadius: size / 4, style: .continuous))
	}
}

struct GitHubReleasesView: View {
	let repo: GitHubRepository
	@ObservedObject private var store = GitHubSources.shared
	@AppStorage("RyukSign.github.showPrereleases") private var showPrereleases = true
	@State private var showAll = false
	private static let collapsedReleaseCount = 5

	private var isSaved: Bool { store.repositories.contains(repo) }

	var body: some View {
		let releases = store.releases[repo]
		let visible = (releases ?? []).filter { showPrereleases || !$0.prerelease }
		let latestID = GitHubRepository.latestStable(in: releases)?.id
		List {
			header(releases)
			if let source = GitHubSource(repo.webURL) {
				GitHubTokenPicker(source: source.id) { Label(String.localized("GitHub Token"), systemImage: "key") }
			}
			if !isSaved {
				Section {
					Text(String.localized("Save this repository to browse and download its releases."))
					Button { toggleSaved() } label: { Label(String.localized("Save Repository"), systemImage: "plus.circle") }
				}
			}
			if let error = store.errors[repo] {
				Section {
					Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
					Button("Retry") { Task { await store.load(repo) } }
					NavigationLink { RepositoryAccessView() } label: { Label(String.localized("Repository Access"), systemImage: "key") }
				} footer: {
					Text(String.localized("Private repositories and higher rate limits need a GitHub token."))
				}
			}
			if let releases {
				if releases.isEmpty {
					Text("No releases with IPA or TIPA assets.")
				} else if visible.isEmpty {
					Text(String.localized("Only pre-releases are available. Turn on Show Pre-releases to see them."))
				}
				ForEach(showAll ? visible : Array(visible.prefix(Self.collapsedReleaseCount))) { release in
					GitHubReleaseSection(repo: repo, release: release, isLatest: release.id == latestID)
				}
				if visible.count > Self.collapsedReleaseCount {
					Section {
						Button(showAll
							? String.localized("Show First %lld", arguments: Self.collapsedReleaseCount)
							: String.localized("Show All Releases (%lld)", arguments: visible.count)) {
							withAnimation { showAll.toggle() }
						}
					}
				}
			} else if isSaved && store.errors[repo] == nil {
				ProgressView("Loading releases…")
			}
		}
		.navigationTitle(repo.id)
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				Menu {
					Button { toggleSaved() } label: {
						isSaved
							? Label(String.localized("Remove Repository"), systemImage: "minus.circle")
							: Label(String.localized("Save Repository"), systemImage: "plus.circle")
					}
					Toggle(isOn: $showPrereleases) { Label(String.localized("Show Pre-releases"), systemImage: "flask") }
					Divider()
					GitHubRepositoryLinkActions(repo: repo)
				} label: {
					Image(systemName: "ellipsis.circle")
				}
			}
		}
		.task { await store.load(repo) }
		.refreshable { await store.load(repo) }
	}

	private func header(_ releases: [GitHubRelease]?) -> some View {
		let parts = repo.id.split(separator: "/").map(String.init)
		return Section {
			HStack(spacing: 14) {
				GitHubMarkIcon(size: 52)
				VStack(alignment: .leading, spacing: 3) {
					Text(parts.last ?? repo.id).font(.headline)
					Text(parts.first ?? repo.id).font(.subheadline).foregroundStyle(.secondary)
					if let releases {
						Text(String.localized("%lld releases with installable assets", arguments: releases.count))
							.font(.caption)
							.foregroundStyle(.secondary)
					}
				}
				Spacer(minLength: 0)
				Button { toggleSaved() } label: {
					Image(systemName: isSaved ? "checkmark.circle.fill" : "plus.circle").font(.title2)
				}
				.buttonStyle(.borderless)
				.accessibilityLabel(isSaved ? String.localized("Remove Repository") : String.localized("Save Repository"))
			}
		}
	}

	private func toggleSaved() {
		guard !isSaved else { store.remove(repo); return }
		do {
			try store.add(repo)
			Task { await store.load(repo) }
		} catch {
			Toast.error(error.localizedDescription, duration: .sticky)
		}
	}
}

private struct GitHubReleaseSection: View {
	let repo: GitHubRepository
	let release: GitHubRelease
	let isLatest: Bool

	var body: some View {
		Section {
			ForEach(release.assets.filter(\.installable)) { asset in
				GitHubAssetRow(item: GitHubDownload(repository: repo, release: release, asset: asset))
			}
			if let notes = release.body?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
				DisclosureGroup(String.localized("Release Notes")) {
					Text(GitHubReleaseNotes.render(notes))
						.font(.footnote)
						.textSelection(.enabled)
				}
			}
		} header: {
			HStack(spacing: 6) {
				Text(title).lineLimit(1)
				if isLatest { badge(String.localized("Latest"), color: .green) }
				if release.prerelease { badge(String.localized("Pre-release"), color: .orange) }
				Spacer(minLength: 0)
				if title != release.tag_name { Text(release.tag_name).lineLimit(1) }
			}
		}
	}

	private var title: String {
		guard let name = release.name, !name.isEmpty else { return release.tag_name }
		return name
	}

	private func badge(_ text: String, color: Color) -> some View {
		Text(text)
			.font(.caption2.bold())
			.textCase(nil)
			.padding(.horizontal, 6)
			.padding(.vertical, 2)
			.background(color.opacity(0.18), in: Capsule())
			.foregroundStyle(color)
	}
}

/// Release notes are untrusted: only inline Markdown is interpreted, images are never loaded, and only HTTPS links stay tappable.
enum GitHubReleaseNotes {
	static func render(_ markdown: String) -> AttributedString {
		guard var text = try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
			return AttributedString(markdown)
		}
		let images = text.runs.filter { $0.imageURL != nil }.map(\.range)
		let unsafeLinks = text.runs.filter { $0.link.map { $0.scheme?.lowercased() != "https" } ?? false }.map(\.range)
		for range in images { text[range].imageURL = nil }
		for range in unsafeLinks { text[range].link = nil }
		return text
	}
}

private struct GitHubAssetRow: View {
	let item: GitHubDownload
	@ObservedObject private var downloads = DownloadManager.shared

	var body: some View {
		let download = downloads.downloads.first { $0.url == item.url }
		HStack(spacing: 12) {
			Image(systemName: "shippingbox.fill").foregroundStyle(.tint).font(.title3)
			VStack(alignment: .leading, spacing: 2) {
				Text(item.asset.name).lineLimit(2)
				HStack(spacing: 6) {
					Text((item.asset.name as NSString).pathExtension.uppercased()).bold()
					if let size = item.asset.size { Text(Int64(size).formattedFileSize) }
					if let count = item.asset.downloadCount {
						Label(String.localized("%lld downloads", arguments: count), systemImage: "arrow.down.circle")
							.labelStyle(.titleAndIcon)
					}
				}
				.font(.caption)
				.foregroundStyle(.secondary)
				.lineLimit(1)
			}
			Spacer(minLength: 8)
			if let download {
				GitHubAssetProgress(download: download).id(ObjectIdentifier(download))
			} else {
				Button(String.localized("Get")) { DownloadManager.shared.startGitHubDownload(item) }
					.buttonStyle(.borderless)
			}
		}
	}
}

private struct GitHubAssetProgress: View {
	let download: Download
	@StateObject private var model = DownloadProgressModel()

	var body: some View {
		HStack(spacing: 8) {
			Text(verbatim: "\(Int(model.phaseProgress * 100))%")
				.font(.caption.monospacedDigit())
				.foregroundStyle(.secondary)
			DownloadPhaseRing(phase: model.phase, progress: model.phaseProgress, size: 24)
			if download.canCancel {
				Button { DownloadManager.shared.cancelDownload(download) } label: {
					Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
				}
				.buttonStyle(.borderless)
				.accessibilityLabel(String.localized("Cancel Download"))
			}
		}
		.onAppear { model.bind(to: download) }
	}
}
