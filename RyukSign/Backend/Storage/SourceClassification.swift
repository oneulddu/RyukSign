import Foundation

struct SourceClassification {
	private var endpoints: Set<String>
	let deniedOrigins: Set<String>
	private let normalizedOrigins: Set<String>
	private var identifiers = Set<String>()
	private(set) var manifestSources = [BackupManifest.Source]()
	private(set) var ordinaryIdentifiers = Set<String>()
	private(set) var restrictedGitHubRepoIDs = Set<String>()

	init(rows: [AltSource], denied: Set<String>) {
		deniedOrigins = denied
		normalizedOrigins = Set(denied.compactMap { URL(string:$0).flatMap(SourceURLPolicy.denialOrigin) })
		endpoints = Set(rows.compactMap { row in
			guard let url = row.sourceURL, row.provenance != SourceProvenance.ordinary.rawValue,
				  row.provenance == SourceProvenance.verifiedCatalog.rawValue || PremiumOrigin.eligibleCatalog(url) else { return nil }
			return SourceURLPolicy.withheldEndpointKey(url)
		})
		for row in rows {
			guard let id = row.identifier else { continue }
			if row.provenance == SourceProvenance.verifiedCatalog.rawValue ||
				row.sourceURL.map({ restricted($0, provenance: row.provenance) }) == true ||
				restrictedIdentifier(id, provenance: row.provenance) {
				identifiers.insert(id)
			}
		}
		endpoints.formUnion(identifiers.compactMap { SourceURLPolicy.webURL($0).map(SourceURLPolicy.withheldEndpointKey) })
		for source in rows {
			guard let id = source.identifier, let url = source.sourceURL,
				  !restricted(url, provenance: source.provenance),
				  !restrictedIdentifier(id, provenance: source.provenance) else {
				for case let field? in [source.sourceURL?.absoluteString, source.iconURL?.absoluteString, source.identifier] {
					if let repo = Self.repositoryAlias(field) { restrictedGitHubRepoIDs.insert(repo) }
				}
				continue
			}
			let icon = source.iconURL.flatMap { restricted($0, provenance: source.provenance) ? nil : $0 }
			manifestSources.append(.init(identifier: id, name: source.name, url: url, iconURL: icon))
			if source.provenance == SourceProvenance.ordinary.rawValue { ordinaryIdentifiers.insert(id) }
		}
	}

	private static let reserved = Set("user-attachments orgs organizations settings login logout sessions join signup search marketplace topics collections events trending explore notifications pulls issues codespaces account billing features pricing about contact enterprise site customer-stories solutions resources why-github new stars watching sponsors apps".split(separator:" ").map(String.init))
	static func repositoryAlias(_ field: String) -> String? {
		let isURL = field.contains("://")
		if !isURL && !field.hasPrefix("github.com/") {
			guard field.split(separator:"/",omittingEmptySubsequences:false).count == 2,
				  let repo = try? GitHubRepository(field), let owner = repo.id.split(separator:"/").first,
				  !reserved.contains(String(owner)) else { return nil }
			return repo.id
		}
		let address = isURL ? field : field.hasPrefix("github.com/") ? "https://" + field : "https://github.com/" + field
		guard let url = URL(string:address), let parts = SourceURLPolicy.denialComponents(url), let host = parts.host else { return nil }
		var path = parts.percentEncodedPath.split(separator:"/")[...]
		switch host {
		case "api.github.com":
			guard path.first == "repos" else { return nil }; path = path.dropFirst()
		case "github.com":
			guard let owner = path.first, !reserved.contains(owner.lowercased()), isURL || path.count == 2 else { return nil }
		case "raw.githubusercontent.com": break
		default: return nil
		}
		guard path.count >= 2 else { return nil }
		return try? GitHubRepository(path.prefix(2).joined(separator:"/")).id
	}

	func restricted(_ url: URL, provenance: String? = SourceProvenance.ordinary.rawValue) -> Bool {
		SourceURLPolicy.exportable(url, identifier: nil) == nil || endpoints.contains(SourceURLPolicy.withheldEndpointKey(url)) ||
			SourceURLPolicy.denialOrigin(url).map(normalizedOrigins.contains) == true ||
			(PremiumOrigin(url) != nil && provenance != SourceProvenance.ordinary.rawValue)
	}

	func restrictedIdentifier(_ text: String, provenance: String? = SourceProvenance.ordinary.rawValue) -> Bool {
		identifiers.contains(text) || SourceURLPolicy.unsafeIdentity(text) ||
			SourceURLPolicy.webURL(text).map { restricted($0, provenance: provenance) } == true
	}
}
