import Foundation
import CoreData
import CryptoKit
import AltSourceKit
import OSLog
import UIKit
import ImageIO

struct PublicSourceID: Codable, Hashable {
	let row: URL
	let endpoint: String
	let identifier: String

	init?(_ source: AltSource) {
		guard !source.objectID.isTemporaryID, let url = source.sourceURL, let id = source.identifier, !id.isEmpty else { return nil }
		row = source.objectID.uriRepresentation()
		endpoint = SourceURLPolicy.endpointKey(url)
		identifier = id
	}
}

enum PublicationFiles {
	static let directory = URL.applicationSupportDirectory.appendingPathComponent("LocalPublication", isDirectory: true)

	static func write(_ data: Data, at url: URL, gate: PublicationCommitGate? = nil, admitting: () throws -> Void = {}) throws {
		var directory = url.deletingLastPathComponent()
		let protection = FileProtectionType.completeUntilFirstUserAuthentication
		let fm = FileManager.default
		try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: protection])
		try fm.setAttributes([.protectionKey: protection], ofItemAtPath: directory.path)
		var excluded = URLResourceValues()
		excluded.isExcludedFromBackup = true
		try directory.setResourceValues(excluded)
		var staged = directory.appendingPathComponent(UUID().uuidString + ".stage")
		try data.write(to: staged, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
		do {
			try staged.setResourceValues(excluded)
			func replace() throws {
				try admitting()
				guard rename(staged.path, url.path) == 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
			}
			if let gate { try gate.install(replace) } else { try replace() }
		} catch {
			try fm.removeItem(at: staged)
			throw error
		}
	}
}

struct PublicAcquisition: Codable, Equatable {
	let source: PublicSourceID
	let origin: AppOrigin
	let asset: URL
	let catalogPath: [URL]
	var assetPath: [URL] = []
	@MainActor func completed(with path: [URL]?) -> Self? {
		guard let path, path.first == asset, let policy = try? PublicCatalog.committed(),
			  PublicationController.shared.canWitness(source), policy.accepts(path: catalogPath, from: source), policy.publicPath(path),
			  let (row,repo,hops) = SourcesViewModel.shared.verifiedListing(where:{ PublicSourceID($0) == source }), policy.verifies(row,repository:repo,path:hops),
			  repo.apps.contains(where:{ $0.id == origin.appID && $0.name == origin.name && policy.listing($0,asset:asset,version:origin.version) }) else { return nil }
		var proof = self
		proof.assetPath = path
		return proof
	}
	private static var directory: URL { PublicationFiles.directory.appendingPathComponent("Acquisitions", isDirectory: true) }
	private static let lock = NSLock()
	private static func file(_ uuid: String?) -> URL? {
		uuid.flatMap(UUID.init(uuidString:)).map { directory.appendingPathComponent($0.uuidString) }
	}
	static func read(_ uuid: String?) -> Self? {
		try? persisted(uuid)
	}
	static func persisted(_ uuid: String?) throws -> Self? {
		guard let path = file(uuid) else { return nil }
		do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf:path)) }
		catch let e as CocoaError where e.code == .fileReadNoSuchFile { return nil }
	}
	static func record(_ proof: Self?, for uuid: String) {
		change { try store(proof, for:uuid) }
	}
	private static func store(_ proof: Self?, for uuid: String) throws {
		guard let path = file(uuid) else { return }
		if let proof { try PublicationFiles.write(JSONEncoder().encode(proof), at:path) }
		else {
			do { try FileManager.default.removeItem(at:path) }
			catch let e as CocoaError where e.code == .fileNoSuchFile {}
		}
	}
	private static func change(_ edit: () throws -> Void) {
		do {
			try lock.withLock(edit)
			NotificationCenter.default.post(name: .init("RyukSign.acquisitionChanged"), object:nil)
		} catch { Logger.misc.error("Could not persist acquisition evidence") }
	}
	static func copy(from uuid: String?, to destination: String) { change { try store(persisted(uuid), for:destination) } }
	static func prune(authority: () throws -> (Set<String>,Set<PublicSourceID>)) throws {
		let fm = FileManager.default
		try lock.withLock {
			let (uuids,sources) = try authority()
			let files: [URL]
			do { files = try fm.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil) }
			catch let e as CocoaError where e.code == .fileReadNoSuchFile { return }
			for file in files {
				let uuid = file.lastPathComponent
				guard UUID(uuidString:uuid)?.uuidString == uuid else { continue }
				if !uuids.contains(uuid.lowercased()) { try fm.removeItem(at:file); continue }
				if let proof = try persisted(uuid), !sources.contains(proof.source) { try fm.removeItem(at:file) }
			}
		}
	}
}

struct PublicCatalog {
	let policy: SourceClassification
	private(set) var sources = Set<PublicSourceID>()
	let stamp: String
	private static let policyVersion = "public-catalog:4"
	private enum Alias: Hashable { case identifier(String), endpoint(String), resource(String,Int,String), repository(String) }
	private var deniedAliases = Set<Alias>()
	private var linked = [PublicSourceID:Set<PublicSourceID>]()

	private struct Descriptor {
		let id: PublicSourceID?, identifier: String?, endpoint: URL?, icon: URL?, provenance: String?, row: URL?
		let aliases: Set<Alias>
		init(_ source: AltSource) {
			id = PublicSourceID(source)
			row = source.objectID.isTemporaryID ? nil : source.objectID.uriRepresentation()
			identifier = source.identifier; endpoint = source.sourceURL; icon = source.iconURL; provenance = source.provenance
			let exact = Set(identifier.map { [Alias.identifier($0)] } ?? [])
			aliases = [identifier, endpoint?.absoluteString, icon?.absoluteString].compactMap { $0 }.reduce(into: exact) {
				$0.formUnion(PublicCatalog.aliases($1))
			}
		}
		var fields: [String?] { [row?.absoluteString, identifier, endpoint?.absoluteString, icon?.absoluteString, provenance] }
	}

	private static func aliases(_ field: String) -> Set<Alias> {
		var result = Set<Alias>()
		if let url = URL(string:field), let parts = SourceURLPolicy.denialComponents(url), let host = parts.host {
			result.insert(.endpoint(SourceURLPolicy.endpointKey(url)))
			if let port = parts.port ?? (parts.scheme == "https" ? 443 : parts.scheme == "http" ? 80 : nil) {
				result.insert(.resource(host,port,parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath))
			}
		}
		if let repo = SourceClassification.repositoryAlias(field) { result.insert(.repository(repo)) }
		return result
	}

	static func committed() throws -> Self {
		let epoch = try CredentialEpoch.read()
		return try Storage.shared.withClassifiedSources { rows, denied in
			let policy = SourceClassification(rows: rows, denied: denied)
			let descriptors = rows.map(Descriptor.init)
			let endpoints = Dictionary(grouping: descriptors) { $0.endpoint.map(SourceURLPolicy.endpointKey) }
			let identifiers = Dictionary(grouping: descriptors, by: \.identifier)
			let rowKeys = descriptors.map { PublicProjection.digest($0.fields.map { $0.map { "+" + $0 } ?? "-" }) }
			let stamp = PublicProjection.digest(policyVersion, String(epoch), PublicProjection.digest(rowKeys.sorted()), PublicProjection.digest(denied.sorted()))
			var catalog = Self(policy: policy, stamp: stamp)
			catalog.deniedAliases = Set(policy.restrictedGitHubRepoIDs.map(Alias.repository))
			var index = [Alias:[Int]](), seeds = Set<Int>()
			for (i, descriptor) in descriptors.enumerated() {
				for alias in descriptor.aliases { index[alias,default:[]].append(i) }
				guard let id = descriptor.id, descriptor.provenance == SourceProvenance.ordinary.rawValue,
					  identifiers[id.identifier]?.count == 1, endpoints[id.endpoint]?.count == 1,
					  let url = descriptor.endpoint, catalog.publicURL(url), catalog.publicText(id.identifier),
					  catalog.publicIcon(descriptor.icon) else { seeds.insert(i); continue }
			}
			var visited = Set<Int>()
			for i in descriptors.indices where !visited.contains(i) {
				var component: Set<Int> = [i], queue = [i], aliases = Set<Alias>()
				while let next = queue.popLast() {
					for alias in descriptors[next].aliases where aliases.insert(alias).inserted {
						for peer in index[alias] ?? [] where component.insert(peer).inserted { queue.append(peer) }
					}
				}
				visited.formUnion(component)
				if !seeds.isDisjoint(with: component) { catalog.deniedAliases.formUnion(aliases); continue }
				let ids = Set(component.compactMap { descriptors[$0].id })
				catalog.sources.formUnion(ids)
				for id in ids { catalog.linked[id] = ids }
			}
			return catalog
		}
	}

	func peers(of id: PublicSourceID) -> Set<PublicSourceID> { linked[id] ?? [] }
	func publicText(_ field: String) -> Bool {
		if let colon = field.firstIndex(of:":") {
			let tail = field[field.index(after:colon)...]
			let scheme = field[..<colon].lowercased()
			if tail.hasPrefix("//") || ["http","https","file","ftp","ssh","git","ws","wss","data","mailto"].contains(scheme) ||
				(tail.first?.isWhitespace == false && URL(string:field)?.scheme != nil) {
				guard let url = SourceURLPolicy.webURL(field) else { return false }
				return publicURL(url)
			}
		}
		return !deniedAliases.contains(.identifier(field)) && !policy.restrictedIdentifier(field) && deniedAliases.isDisjoint(with: Self.aliases(field))
	}
	func publicURL(_ url: URL) -> Bool {
		url.baseURL == nil && url.scheme?.lowercased() == "https" && url.query == nil && url.fragment == nil &&
			SourceURLPolicy.webURL(url.absoluteString) != nil && !policy.restricted(url) &&
			!policy.restrictedIdentifier(url.absoluteString) && deniedAliases.isDisjoint(with: Self.aliases(url.absoluteString))
	}
	func publicIcon(_ icon: URL?) -> Bool {
		guard let icon else { return true }
		return icon.absoluteString.hasPrefix("data:image/png;base64,") || publicURL(icon)
	}
	func listing(_ app: ASRepository.App, asset: URL?, version: String?) -> Bool {
		guard let id = app.id, let name = app.name, !name.isEmpty, let version, let asset,
			  let current = app.currentDownloadUrl, publicURL(current) else { return false }
		return [id,name,version].allSatisfy(publicText) && publicIcon(app.iconURL) && publicURL(asset) &&
			(app.currentVersion == version && app.currentDownloadUrl == asset ||
			 app.versions?.contains { $0.version == version && $0.downloadURL == asset } == true)
	}
	func story(_ story: PublicProjection.Story) -> PublicProjection.Story? {
		guard sources.contains(story.source), publicText(story.title), publicText(story.caption) else { return nil }
		var safe = story
		safe.article = story.article.flatMap { publicURL($0) ? $0 : nil }
		return safe
	}
	func accepts(_ repository: ASRepository, from source: PublicSourceID) -> Bool {
		sources.contains(source) && (repository.id == nil || repository.id == source.identifier) &&
			repository.id.map(publicText) != false && [repository.website,repository.headerURL,repository.patreonURL].compactMap { $0 }.allSatisfy(publicURL) && publicIcon(repository.currentIconURL)
	}
	func accepts(path: [URL], from source: PublicSourceID) -> Bool {
		sources.contains(source) && path.first.map(SourceURLPolicy.endpointKey) == source.endpoint && publicPath(path)
	}
	func publicPath(_ path: [URL]) -> Bool {
		!path.isEmpty && path.allSatisfy(publicURL)
	}
	func verifies(_ row: AltSource, repository: ASRepository, path: [URL]) -> Bool {
		guard let source = PublicSourceID(row) else { return false }
		return accepts(repository, from: source) && accepts(path: path, from: source)
	}

	@MainActor static func acquisition(_ app: ASRepository.App, url: URL, version: String?, expectation: ImportExpectation? = nil) -> PublicAcquisition? {
		guard let id = app.id, let source = app.sourceIdentifier, let policy = try? committed(),
			  let (sourceRow, repository, path) = SourcesViewModel.shared.anonymousCatalog(for: app),
			  let row = PublicSourceID(sourceRow), PublicationController.shared.canWitness(row), policy.verifies(sourceRow, repository: repository, path: path),
			  let listing = repository.apps.first(where: { $0.name == app.name && SourcesViewModel.listing($0, matches: app, at: url) }),
			  let selected = version ?? app.currentVersion, let name = listing.name,
			  policy.listing(listing, asset:url, version:selected)
		else { return nil }
		let origin = AppOrigin(source: source, appID: id, name: name, version: selected, downloadURL: url, expectation: expectation)
		return PublicAcquisition(source: row, origin: origin, asset: url, catalogPath: path)
	}
}

struct PublicProjection {
	struct Update: Codable, Equatable {
		let copy: UUID
		let name: String
		let version: String
		let source: PublicSourceID
		let png: Data?
	}
	struct Story: Codable, Equatable {
		let key: String
		let source: PublicSourceID
		let title: String
		let caption: String
		var article: URL?
		let notify: Bool
	}
	let checked: Date
	let updates: [Update]
	let feeds: [PublicSourceID: [Story]]
	let libraryStamp: String?

	static func digest(_ parts: String...) -> String {
		digest(parts)
	}
	static func digest(_ parts: [String]) -> String {
		var hash = SHA256()
		for part in parts {
			var size = UInt64(part.utf8.count).bigEndian
			withUnsafeBytes(of: &size) { hash.update(bufferPointer: $0) }
			hash.update(data: Data(part.utf8))
		}
		return hash.finalize().map { String(format: "%02x", $0) }.joined()
	}
	static func fingerprint<T: Encodable>(_ value: T) throws -> String {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
		return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
	}

	struct Library {
		let copies: [AppInfoPresentable]
		let origins: [String: AppOrigin]
		let proofs: [String: PublicAcquisition]
		let pins: [String:AppOrigin]
		let ignored: Set<String>
		let stamp: String?
		@MainActor init() throws {
			let context = Storage.shared.context
			let fetched: [AppInfoPresentable]? = try? {
				try Storage.shared.requireReady()
				return try context.fetch(Signed.fetchRequest()).map { $0 as AppInfoPresentable } +
					context.fetch(Imported.fetchRequest()).map { $0 as AppInfoPresentable }
			}()
			copies = fetched ?? []
			let stored = try? AppOrigins.shared.persisted()
			origins = stored ?? [:]
			let storedPins = try? AppUpdateChecker.persistedPins(), storedIgnored = try? SkippedUpdatesManager.persistedIDs()
			pins = storedPins ?? [:]
			ignored = storedIgnored ?? []
			var evidence = [String: PublicAcquisition]()
			var readable = fetched != nil && stored != nil && storedPins != nil && storedIgnored != nil
			var keys = [String]()
			for copy in copies {
				guard let id = copy.uuid else { continue }
				do { evidence[id] = try PublicAcquisition.persisted(id) }
				catch { readable = false }
				keys.append(try PublicProjection.fingerprint([id, copy.identifier, copy.originalIdentifier, copy.version]))
			}
			proofs = evidence
			stamp = readable ? try PublicProjection.digest(PublicProjection.digest(keys.sorted()), PublicProjection.fingerprint(origins), PublicProjection.fingerprint(evidence), PublicProjection.fingerprint(pins), PublicProjection.digest(ignored.sorted())) : nil
		}
	}

	private static func text(_ value: String, bytes: Int) -> String {
		var prefix = value.utf8.prefix(bytes)
		while !prefix.isEmpty {
			if let text = String(bytes: prefix, encoding: .utf8) { return text }
			prefix = prefix.dropLast()
		}
		return ""
	}

	private static func inlineIcon(_ url: URL?) -> Data? {
		let prefix = "data:image/png;base64,"
		guard let text = url?.absoluteString, text.hasPrefix(prefix), text.utf8.count <= prefix.utf8.count + 4 * ((UpdatesEnvelope.iconBytes + 2) / 3),
			  let data = Data(base64Encoded:String(text.dropFirst(prefix.count))), UpdatesEnvelope.validIcon(data) else { return nil }
		return data
	}

	@MainActor init?(catalog: PublicCatalog, listings: [PublicSourceID: ASRepository], checked: Date) throws {
		let eligible = listings.filter { catalog.accepts($0.value, from: $0.key) }
		guard !eligible.isEmpty else { return nil }
		func allowed(_ fields: String?...) -> Bool {
			fields.compactMap { $0 }.allSatisfy(catalog.publicText)
		}
		let sources = eligible.sorted { $0.key.identifier < $1.key.identifier }.map { source, repository -> AppUpdateChecker.SourceSnapshot in
			var repo = repository
			repo.apps = repo.apps.filter {
				$0.sourceIdentifier == source.identifier && catalog.listing($0, asset:$0.currentDownloadUrl, version:$0.currentVersion)
			}
			return .init(id: source.identifier, name: "", repository: repo)
		}
		let local = try Library()
		let copies = local.copies, origins = local.origins
		libraryStamp = local.stamp
		let uuidCounts = Dictionary(grouping: copies.compactMap { $0.uuid.flatMap(UUID.init(uuidString:)) }, by: { $0 })
		let library = copies.compactMap { copy -> AppUpdateChecker.LibraryEntry? in
			guard let uuid = copy.uuid, let identity = UUID(uuidString: uuid), uuidCounts[identity]?.count == 1, let proof = local.proofs[uuid],
				  eligible[proof.source] != nil, catalog.accepts(path: proof.catalogPath, from: proof.source),
				  proof.assetPath.first == proof.asset, catalog.publicPath(proof.assetPath),
				  let repo = sources.first(where: { $0.id == proof.source.identifier })?.repository, let origin = origins[uuid], origin == proof.origin,
				  let appID = origin.appID, repo.apps.contains(where: { $0.id == appID && $0.sourceIdentifier == origin.source &&
					  catalog.listing($0, asset:proof.asset, version:origin.version) }),
				  allowed(copy.originalIdentifier, copy.identifier, origin.source, origin.appID, origin.name, origin.version, proof.asset.absoluteString)
			else { return nil }
			return .init(copy, origins: [uuid: origin])
		}.sorted { $0.uuid < $1.uuid }
		let pins = local.pins.filter { key, pin in
			sources.contains { $0.id == pin.source && $0.repository.apps.contains { $0.id == pin.appID && $0.name == pin.name } } &&
				allowed(key, pin.source, pin.appID, pin.name, pin.version)
		}
		let ranked = AppUpdateChecker._compute(.init(sources: sources, library: library, ignored: local.ignored, pins: pins))
		updates = ranked.updates.compactMap { result -> Update? in
			let best = result.best
			guard let copy = UUID(uuidString: result.libraryUUID), let name = best.app.name,
				  let source = eligible.keys.first(where: { $0.identifier == best.sourceID }) else { return nil }
			return .init(copy: copy, name: Self.text(name, bytes: 400), version: Self.text(best.version, bytes: 192), source: source, png: Self.inlineIcon(best.app.iconURL))
		}.sorted { ($0.name, $0.copy.uuidString) < ($1.name, $1.copy.uuidString) }
		feeds = Dictionary(uniqueKeysWithValues: eligible.map { source, repo in
			(source, (repo.news ?? []).compactMap { news -> Story? in
				guard !news.id.isEmpty, allowed(news.id, news.title, news.caption, news.appID ?? nil) else { return nil }
				return catalog.story(Story(key: Self.digest(source.row.absoluteString, source.identifier, source.endpoint, news.id), source: source,
							 title: Self.text(news.title, bytes: 640), caption: Self.text(news.caption, bytes: 3200),
							 article: news.url, notify: news.notify))
			})
		})
		self.checked = checked
	}
}
