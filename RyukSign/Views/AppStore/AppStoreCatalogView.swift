import SwiftUI
import CoreData
import AltSourceKit
import NimbleExtensions

struct AppStoreCatalogView: View {
	private enum Phase {
		case idle, loading, results([CatalogApp], String), failure(String)
	}

	private static let countries = ["kr", "us", "jp", "gb", "de", "fr", "ca", "au", "tw", "hk"]
	@State private var country: String = {
		let region = AppStoreCatalogService.storefront()
		return countries.contains(region) ? region : "kr"
	}()
	@State private var term = ""
	@State private var phase = Phase.idle
	@State private var generation = CatalogGeneration()
	@State private var search: Task<Void, Never>?
	@ObservedObject private var sources = SourcesViewModel.shared
	@FetchRequest(entity: Signed.entity(), sortDescriptors: []) private var signed: FetchedResults<Signed>
	@FetchRequest(entity: Imported.entity(), sortDescriptors: []) private var imported: FetchedResults<Imported>

	var body: some View {
		List {
			Section {
				Picker(String.localized("Storefront"), selection: $country) {
					ForEach(Self.countries, id: \.self) { Text($0.uppercased()).tag($0) }
				}
				TextField(String.localized("App name or keyword"), text: $term)
					.submitLabel(.search)
					.onSubmit(submit)
				Button(String.localized("Search"), action: submit)
					.disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
			}
			switch phase {
			case .idle: Text(String.localized("Enter a search to browse the App Store."))
			case .loading: ProgressView(String.localized("Searching App Store"))
			case .failure(let message): Text(message)
			case .results(let apps, let storefront):
				if apps.isEmpty { Text(String.localized("No results")) }
				else {
					let library = signed.map { ($0.identifier, $0.originalIdentifier) } + imported.map { ($0.identifier, $0.originalIdentifier) }
					let sourceIDs = Set(sources.sources.values.flatMap { $0.apps.compactMap(\.id) })
					ForEach(apps, id: \.trackId) { app in
						CatalogRow(app: app, country: storefront, inLibrary: library.contains {
							AppStoreCatalogService.matches(app.bundleId, identifier: $0.0, originalIdentifier: $0.1)
						}, inSources: sourceIDs.contains(app.bundleId))
					}
				}
			}
		}
		.navigationTitle(String.localized("App Store Catalog"))
		.onChange(of: term) { _ in reset() }
		.onChange(of: country) { _ in reset() }
		.onDisappear { reset() }
	}

	private func reset() {
		_ = generation.advance()
		search?.cancel()
		phase = .idle
	}

	private func submit() {
		let query = term.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !query.isEmpty else { return }
		search?.cancel()
		let token = generation.advance()
		let storefront = country
		phase = .loading
		search = Task { @MainActor in
			let next: Phase
			do {
				next = .results(try await AppStoreCatalogService.apps(.search(query), country: storefront), storefront)
			} catch CatalogFailure.status(429) {
				next = .failure(.localized("Too many requests. Try again later."))
			} catch let error as URLError where error.code == .notConnectedToInternet {
				next = .failure(.localized("You’re offline. Connect and search again."))
			} catch {
				next = .failure(.localized("The App Store search failed. Try again."))
			}
			if generation.accepts(token) { phase = next }
		}
	}
}

private struct CatalogRow: View {
	let app: CatalogApp
	let country: String
	let inLibrary, inSources: Bool
	private var unknown: String { .localized("Unknown") }

	private var meetsMinimum: Bool {
		guard let value = app.minimumOsVersion else { return false }
		let parts = value.split(separator: ".", omittingEmptySubsequences: false)
		guard (1...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return false }
		let numbers = parts.compactMap { Int($0) }
		guard numbers.count == parts.count else { return false }
		let padded = numbers + [0, 0]
		return ProcessInfo.processInfo.isOperatingSystemAtLeast(
			OperatingSystemVersion(majorVersion: padded[0], minorVersion: padded[1], patchVersion: padded[2]))
	}

	var body: some View {
		Section {
			HStack {
				CatalogArtwork(url: app.artworkUrl100.flatMap(URL.init(string:)))
				VStack(alignment: .leading) {
					Text(app.trackName ?? unknown).font(.headline)
					Text(app.artistName ?? unknown).foregroundStyle(.secondary)
				}
			}
			if inLibrary { Label(String.localized("In Library"), systemImage: "books.vertical") }
			if inSources { Label(String.localized("In Sources"), systemImage: "list.bullet") }
			LabeledContent(String.localized("Version"), value: app.version ?? unknown)
			LabeledContent(String.localized("Release Date"), value: (app.currentVersionReleaseDate ?? app.releaseDate)
				.flatMap { ISO8601DateFormatter().date(from: $0) }?.formatted(date: .abbreviated, time: .omitted) ?? unknown)
			LabeledContent(String.localized("Minimum OS"), value: app.minimumOsVersion ?? unknown)
			if meetsMinimum { Label(String.localized("Meets Minimum OS"), systemImage: "checkmark.circle") }
			LabeledContent(String.localized("Bundle ID"), value: app.bundleId)
			LabeledContent(String.localized("Size"), value: app.fileSizeBytes.flatMap { Int64($0) }.flatMap {
				$0 >= 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil
			} ?? unknown)
			if let notes = app.releaseNotes, !notes.isEmpty {
				DisclosureGroup(String.localized("Release Notes")) { Text(notes) }
			}
			if let url = AppStoreHelper.link(trackId: app.trackId, country: country) {
				Link(String.localized("Open in App Store"), destination: url)
				Button(String.localized("Copy Link")) { UIPasteboard.general.url = url }
			}
			Button(String.localized("Copy Bundle ID")) { UIPasteboard.general.string = app.bundleId }
		}
	}
}

private struct CatalogArtwork: View {
	let url: URL?
	@State private var loaded: (URL, CGImage)?

	var body: some View {
		Group {
			if let loaded, loaded.0 == url {
				Image(decorative: loaded.1, scale: 1).resizable()
			} else {
				Image(systemName: "app.fill").resizable().foregroundStyle(.secondary)
			}
		}
		.frame(width: 48, height: 48)
		.clipShape(RoundedRectangle(cornerRadius: 10))
		.accessibilityHidden(true)
		.task(id: url) {
			loaded = nil
			guard let url, let image = try? await AppStoreCatalogService.artwork(url), !Task.isCancelled else { return }
			loaded = (url, image)
		}
	}
}
