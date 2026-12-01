import Foundation

enum LocalIntent: Equatable {
	case downloads, updates, news(UUID), sources

	static func parse(_ url: URL) -> Self? {
		let text = url.absoluteString
		if text == "feather://downloads" { return .downloads }
		if text == "feather://updates" { return .updates }
		let prefix = "feather://news/"
		if text.hasPrefix(prefix), let uuid = canonicalUUID(String(text.dropFirst(prefix.count))) { return .news(uuid) }
		return nil
	}
	static func canonicalUUID(_ text: String) -> UUID? {
		guard let uuid = UUID(uuidString: text), uuid.uuidString.lowercased() == text.lowercased() else { return nil }
		return uuid
	}
	@MainActor static func open(_ url: URL, navigate: (Self) -> Void, handleImport: (URL) -> Void) {
		if let intent = parse(url) { navigate(intent); return }
		if url.scheme?.lowercased() == "feather", let host = url.host?.lowercased(), ["downloads", "updates", "news"].contains(host) {
			if host == "news" { navigate(.sources) }
			return
		}
		handleImport(url)
	}
	static func isDownloadAlert(_ id: String) -> Bool {
		id == "merged_download_progress" || id.hasPrefix("completion_") || id.hasPrefix("pause_")
	}
	static func isScopeAlert(_ id: String) -> Bool {
		id.hasPrefix(updatePrefix) || id.hasPrefix("ryuksign.news.")
	}
	static let updatePrefix = "ryuksign.updates."
	static func alert(_ id: String) -> Self? {
		if isDownloadAlert(id) { return .downloads }
		if id.hasPrefix(updatePrefix) { return .updates }
		let prefix = "ryuksign.news."
		if id.hasPrefix(prefix), let uuid = canonicalUUID(String(id.dropFirst(prefix.count))) { return .news(uuid) }
		return nil
	}
}
