import Foundation
import CoreData
import Combine
import WidgetKit
import UserNotifications
import UIKit
import BackgroundTasks
import AltSourceKit
import OSLog
import CryptoKit

struct FeedBaseline: Codable, Equatable {
	private static let capacity = 512
	private var seen: Set<String>?

	mutating func observe(_ keys: [String]) -> Set<String> {
		let current = Set(keys)
		let previous = seen
		seen = current.count > Self.capacity ? nil : current
		guard let previous, seen != nil else { return [] }
		seen?.formUnion(previous.subtracting(current).sorted().prefix(Self.capacity - current.count))
		return current.subtracting(previous)
	}
}

private struct PublicationLedger: Codable, Equatable {
	var schema = 2
	var transactionID: UUID?
	var lastAppliedRevocationID: UUID?
	var catalogStamp: String?
	struct Widget: Codable, Equatable { let selection: UpdatesEnvelope.Selection, libraryStamp: String }
	var widgetBinding: Widget?
	var publishedSources: Set<PublicSourceID>?
	enum Phase: String, Codable { case pending, accepted }
	struct StoryIntent: Codable, Equatable { var story: PublicProjection.Story, phase: Phase }
	struct UpdateIntent: Codable, Equatable {
		let token: UUID, keys: [PublicSourceID:Set<String>]
		var checked: Date
		var phase: Phase
		var id: String { LocalIntent.updatePrefix + token.uuidString }
		var count: Int { keys.values.reduce(0) { $0 + $1.count } }
	}
	var updateIntent: UpdateIntent?
	var updatesLibraryStamp: String?
	var deniedSources: Set<PublicSourceID>?
	static let legacyUpdateID = LocalIntent.updatePrefix + "available"
	var news: [PublicSourceID: FeedBaseline] = [:]
	var updates: [PublicSourceID: FeedBaseline] = [:]
	var stories: [UUID:StoryIntent] = [:]
	init() {}
	init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy:CodingKeys.self)
		schema = try c.decodeIfPresent(Int.self,forKey:.schema) ?? 1
		guard (1...2).contains(schema) else { throw DecodingError.dataCorruptedError(forKey:.schema,in:c,debugDescription:"Unknown publication ledger") }
		transactionID = try c.decodeIfPresent(UUID.self, forKey:.transactionID)
		lastAppliedRevocationID = try c.decodeIfPresent(UUID.self,forKey:.lastAppliedRevocationID)
		catalogStamp = try c.decodeIfPresent(String.self,forKey:.catalogStamp)
		publishedSources = try c.decodeIfPresent(Set<PublicSourceID>.self,forKey:.publishedSources)
		widgetBinding = try c.decodeIfPresent(Widget.self,forKey:.widgetBinding)
		updatesLibraryStamp = try c.decodeIfPresent(String.self,forKey:.updatesLibraryStamp)
		deniedSources = try c.decodeIfPresent(Set<PublicSourceID>.self,forKey:.deniedSources)
		news = try c.decode([PublicSourceID:FeedBaseline].self,forKey:.news)
		updates = try c.decode([PublicSourceID:FeedBaseline].self,forKey:.updates)
		if schema == 1 {
			enum Legacy: String, CodingKey { case routes,receipt,provisionalNews }
			struct Receipt: Decodable { let token:UUID, keys:[PublicSourceID:Set<String>], checked:Date }
			let old = try decoder.container(keyedBy:Legacy.self)
			let provisional = try old.decodeIfPresent(Set<UUID>.self,forKey:.provisionalNews) ?? []
			stories = try old.decode([UUID:PublicProjection.Story].self,forKey:.routes).filter { !provisional.contains($0.key) }.mapValues { .init(story:$0,phase:.accepted) }
			if let r = try old.decodeIfPresent(Receipt.self,forKey:.receipt) {
				updateIntent = .init(token:r.token,keys:r.keys.filter { !$0.value.isEmpty },checked:r.checked,phase:.accepted)
			}
		} else {
			stories = try c.decode([UUID:StoryIntent].self,forKey:.stories)
			updateIntent = try c.decodeIfPresent(UpdateIntent.self,forKey:.updateIntent)
		}
	}
	static let file = PublicationFiles.directory.appendingPathComponent("ledger.json")
	var owned: Set<String> {
		var ids = Set(stories.keys.map { "ryuksign.news." + $0.uuidString })
		if let updateIntent { ids.insert(updateIntent.id) }
		return ids
	}
	func content(_ id: String) -> (title:String,body:String,phase:Phase)? {
		if case let .news(token) = LocalIntent.alert(id), let intent = stories[token] { return (intent.story.title,intent.story.caption,intent.phase) }
		if let aggregate = updateIntent, aggregate.id == id { return ("App updates available","\(aggregate.count) new public app updates",aggregate.phase) }
		return nil
	}

	mutating func observe(_ projection: PublicProjection, newsEnabled: Bool, updatesEnabled: Bool, background: Bool) {
		let current = Dictionary(projection.feeds.values.joined().map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
		stories = stories.compactMapValues { old in
			guard projection.feeds[old.story.source] != nil else { return old }
			guard let story = current[old.story.key], story.notify, story.title == old.story.title, story.caption == old.story.caption else { return nil }
			return .init(story:story,phase:old.phase)
		}
		var delta = [PublicSourceID:Set<String>](), currentKeys = [PublicSourceID:Set<String>]()
		for (source, feed) in projection.feeds {
			if newsEnabled {
				var fresh = news[source, default: FeedBaseline()].observe(feed.map(\.key))
				for story in feed where fresh.remove(story.key) != nil && story.notify && background {
					let token = UUID()
					stories[token] = .init(story:story,phase:.pending)
				}
			}
			if updatesEnabled {
				let keys = projection.updates.filter { $0.source == source }.map { PublicProjection.digest($0.copy.uuidString, $0.version) }
				currentKeys[source] = Set(keys)
				let fresh = updates[source, default: FeedBaseline()].observe(keys)
				if background && !fresh.isEmpty { delta[source] = fresh }
			}
		}
		guard updatesEnabled else { return }
		if let old = updateIntent {
			let survives = old.keys.allSatisfy { $0.value.isSubset(of:currentKeys[$0.key] ?? []) }
			if survives && delta.isEmpty { updateIntent?.checked = projection.checked; return }
			if old.phase == .pending {
				for (source,keys) in old.keys {
					let keep = keys.intersection(currentKeys[source] ?? [])
					if !keep.isEmpty { delta[source,default:[]].formUnion(keep) }
				}
			}
		}
		updateIntent = delta.isEmpty ? nil : .init(token:UUID(),keys:delta,checked:projection.checked,phase:.pending)
	}
	func save(gate: PublicationCommitGate? = nil, admitting: () throws -> Void = {}) throws {
		try PublicationFiles.write(JSONEncoder().encode(self), at:Self.file,gate:gate,admitting:admitting)
	}
	enum Revocation: Codable { case all, library, news, updates, sources(Set<PublicSourceID>) }
	mutating func revoke(_ reason: Revocation) {
		switch reason {
		case .all: let applied = lastAppliedRevocationID; self = Self(); lastAppliedRevocationID = applied
		case .library: widgetBinding = nil; updateIntent = nil; updatesLibraryStamp = nil
		case .updates: updateIntent = nil; updatesLibraryStamp = nil; updates.removeAll()
		case .news: news.removeAll(); stories.removeAll()
		case .sources(let ids):
			deniedSources = (deniedSources ?? []).union(ids)
			for id in ids { news[id] = nil; updates[id] = nil }
			stories = stories.filter { !ids.contains($0.value.story.source) }
			if publishedSources?.isDisjoint(with:ids) == false { widgetBinding = nil }
			if updateIntent?.keys.contains(where:{ ids.contains($0.key) }) == true { updateIntent = nil }
		}
	}
}

final class PublicationCommitGate: @unchecked Sendable {
	private let lock = NSLock()
	private var cancelled = false
	func cancel() { lock.withLock { cancelled = true } }
	func install(_ replace: () throws -> Void) throws {
		try lock.withLock {
			guard !cancelled else { throw CancellationError() }
			try replace()
		}
	}
}

private struct RevocationJournal: Codable {
	static let file = PublicationFiles.directory.appendingPathComponent("revocations.json")
	var id = UUID()
	private struct Targets: Codable {
		var library = false, news = false, updates = false, sources = Set<PublicSourceID>()
	}
	private enum Scope: Codable { case all, scoped(Targets) }
	private var scope = Scope.scoped(Targets())
	mutating func include(_ reason: PublicationLedger.Revocation) {
		id = UUID()
		guard case .scoped(var targets) = scope else { return }
		switch reason {
		case .all: scope = .all; return
		case .library: targets.library = true
		case .news: targets.news = true
		case .updates: targets.updates = true
		case let .sources(ids): targets.sources.formUnion(ids)
		}
		scope = .scoped(targets)
	}
	func apply(to value: inout PublicationLedger) {
		guard value.lastAppliedRevocationID != id else { return }
		switch scope {
		case .all: value.revoke(.all)
		case let .scoped(s):
			if s.library { value.revoke(.library) }
			if s.news { value.revoke(.news) }
			if s.updates { value.revoke(.updates) }
			if !s.sources.isEmpty { value.revoke(.sources(s.sources)) }
		}
		value.lastAppliedRevocationID = id
	}
	func save() throws { try PublicationFiles.write(JSONEncoder().encode(self),at:Self.file) }
	mutating func merge(_ previous: Self) {
		id = UUID()
		switch previous.scope {
		case .all: scope = .all
		case let .scoped(p):
			guard case .scoped(var s) = scope else { return }
			s.library = s.library || p.library; s.news = s.news || p.news; s.updates = s.updates || p.updates
			s.sources.formUnion(p.sources); scope = .scoped(s)
		}
	}
}

private struct PublicationCheckpoint: Codable {
	let version: Int, transactionID: UUID
	enum Operation: Codable { case publish([String], widget: Bool), revoke(PublicationLedger.Revocation) }
	let operation: Operation
	static let file = PublicationFiles.directory.appendingPathComponent("pending-cleanup")
	init(_ operation: Operation) { version = 1; transactionID = UUID(); self.operation = operation }
	func save() throws { try PublicationFiles.write(JSONEncoder().encode(self), at:Self.file) }
}

@MainActor
final class PublicationController: ObservableObject {
	static let shared = PublicationController()
	static let taskID = "ryuk2.anoxclan.com.updateCheck"
	@Published private(set) var generation: UInt64 = 0
	private var revision: UInt64 = 0
	private var lastAuthorityCut: UInt64 = 0
	private var settledAt: [PublicSourceID: UInt64] = [:]
	private var denialRevision: UInt64 = 0
	private var publishingSources: Set<PublicSourceID> = []
	private var ready = false
	private var committed = PublicationLedger()
	private var ledger = PublicationLedger()
	private var journal: RevocationJournal?
	private var journalDirty = false
	private var legacyCheckpoint: PublicationCheckpoint?
	private var cleanup: Task<Void, Never>?
	private var delivery: Task<Bool, Never>?
	private var subscriptions = Set<AnyCancellable>()
	private let center = UNUserNotificationCenter.current()

	func start() {
		let nc = NotificationCenter.default
		let libraryEvents: Set<Notification.Name> = [AppOrigins.didChange,.init("RyukSign.acquisitionChanged"),.init("RyukSign.updatePinsChanged"),.init("Feather.skippedUpdatesChanged")]
		for event in libraryEvents.union([PremiumAuthority.didChange, RepositoryProvider.didChange, .init("RyukSign.localPublicationReset")]) {
			nc.publisher(for: event).sink { [weak self] note in
				let revoke = { @MainActor in
					self?.invalidate(librarySave: libraryEvents.contains(event))
					if event.rawValue == "RyukSign.localPublicationReset" { self?.schedule() }
				}
				if Thread.isMainThread { MainActor.assumeIsolated(revoke) }
				else { Task { @MainActor in revoke() } }
			}.store(in: &subscriptions)
		}
		nc.publisher(for: .NSManagedObjectContextDidSave, object: Storage.shared.context).sink { [weak self] note in
			let changed = [NSInsertedObjectsKey, NSDeletedObjectsKey, NSUpdatedObjectsKey].flatMap { Array(note.userInfo?[$0] as? Set<NSManagedObject> ?? []) }
			if changed.contains(where: { $0 is AltSource || $0 is NonExportableOrigin }) {
				self?.invalidate()
			} else if changed.contains(where: { $0 is Signed || $0 is Imported }) { self?.invalidate(librarySave: true) }
		}.store(in: &subscriptions)
		nc.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification).sink { [weak self] _ in
			self?.recover()
		}.store(in: &subscriptions)
		SourcesViewModel.shared.beginCheck = { self.beginCheck() }
		recover()
		schedule()
	}

	private static func load<T: Decodable>(_ type: T.Type, at file: URL) throws -> T? {
		do { return try JSONDecoder().decode(type, from:Data(contentsOf:file)) }
		catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
	}
	private func recover() {
		let catalog: PublicCatalog
		do { catalog = try PublicCatalog.committed() } catch { revokeAll(); return }
		do {
			let disk = try Self.load(PublicationLedger.self, at:PublicationLedger.file) ?? PublicationLedger()
			let onDisk = try Self.load(RevocationJournal.self,at:RevocationJournal.file)
			if !journalDirty { journal = onDisk }
			else if let onDisk, onDisk.id != disk.lastAppliedRevocationID { journal?.merge(onDisk) }
			let checkpoint = try Self.load(PublicationCheckpoint.self,at:PublicationCheckpoint.file)
			let retainMask = committed == disk && ledger != committed
			committed = disk
			if !retainMask { ledger = disk }
			ready = true
			legacyCheckpoint = checkpoint
			if let checkpoint, checkpoint.version != 1 { revokeAll(); return }
			if let checkpoint, checkpoint.transactionID != disk.transactionID && checkpoint.transactionID != disk.lastAppliedRevocationID {
				switch checkpoint.operation {
				case let .publish(ids,_): remove(ids.filter(LocalIntent.isScopeAlert))
				case let .revoke(reason): ledger.revoke(reason); ledger.lastAppliedRevocationID = checkpoint.transactionID
				}
			}
			if let previous = ledger.catalogStamp, previous != catalog.stamp { ledger.revoke(.all) }
			ledger.schema = 2
			journal?.apply(to:&ledger)
			ledger.stories = PublicationConsent.Channel.news.enabled ? ledger.stories.compactMapValues { intent in
				guard let story = catalog.story(intent.story), ledger.deniedSources?.contains(story.source) != true else { return nil }
				return .init(story:story,phase:intent.phase)
			} : [:]
			ledger.news = ledger.news.filter { catalog.sources.contains($0.key) && PublicationConsent.Channel.news.enabled }
			if !PublicationConsent.Channel.updates.enabled { ledger.revoke(.updates) }
			let library: String?
			do { try pruneAcquisitions(catalog); library = try PublicProjection.Library().stamp }
			catch { library = nil }
			restrictUpdates(catalog,library:library)
			_ = flushRestrictions()
		} catch is DecodingError { revokeAll() }
		catch { ready = false }
	}
	private func restrictUpdates(_ catalog: PublicCatalog, library: String?) {
		let coverage = ledger.publishedSources ?? []
		if let w = ledger.widgetBinding {
			if let file = UpdatesEnvelope.file, library == w.libraryStamp, !coverage.isEmpty, coverage.isSubset(of:catalog.sources),
			   coverage.isDisjoint(with:ledger.deniedSources ?? []) {
				do { if try UpdatesEnvelope.bound(w.selection,at:file,now:Date()) == nil { ledger.widgetBinding = nil } }
				catch { /* Keep the binding; reconciliation withdraws only the selector while unreadable. */ }
			} else { ledger.widgetBinding = nil }
		}
		if library == nil || ledger.updatesLibraryStamp != library {
			ledger.updateIntent = nil; ledger.updatesLibraryStamp = nil
		}
		if let r = ledger.updateIntent {
			let keys = Set(r.keys.keys)
			if !PublicationConsent.Channel.updates.enabled || r.checked > Date() || Date().timeIntervalSince(r.checked) >= UpdatesEnvelope.validity ||
				keys.isEmpty || r.keys.values.contains(where:\.isEmpty) || !keys.isSubset(of:coverage.intersection(catalog.sources)) ||
				!keys.isDisjoint(with:ledger.deniedSources ?? []) { ledger.updateIntent = nil }
		}
	}
	private func flushRestrictions() -> Bool {
		do {
			if journalDirty { try journal?.save(); journalDirty = false }
			if ledger != committed {
				try ledger.save()
				committed = ledger
			}
			return reconcile()
		} catch {
			_ = reconcile()
			return false
		}
	}

	func resolve(_ token: UUID) -> PublicProjection.Story? {
		guard ready, PublicationConsent.Channel.news.enabled, let story = ledger.stories[token]?.story, ledger.deniedSources?.contains(story.source) != true,
			  let catalog = try? PublicCatalog.committed(), ledger.catalogStamp == catalog.stamp
		else { return nil }
		return catalog.story(story)
	}
	func canWitness(_ id: PublicSourceID) -> Bool { ready && ledger.deniedSources?.contains(id) != true }

	func invalidate(refresh: Bool = true, channel: PublicationConsent.Channel? = nil, librarySave: Bool = false) {
		generation += 1
		let reason: PublicationLedger.Revocation = librarySave ? .library : channel == .news ? .news : channel == .updates ? .updates : .all
		commitRevocation(reason)
		SourcesViewModel.shared.invalidateFetchKey(clearProvenance: !librarySave && channel == nil)
		if !librarySave && channel == nil {
			lastAuthorityCut = revision
			settledAt.removeAll()
		}
		let epoch = generation
		Task {
			await cleanup?.value
			guard epoch == generation else { return }
			do {
				let context = Storage.shared.context
				try Storage.shared.requireReady()
				let catalog = try PublicCatalog.committed()
				if refresh {
					let rows = try context.fetch(AltSource.fetchRequest())
					if librarySave {
						_ = await SourcesViewModel.shared.backgroundCheck(rows.filter { PublicSourceID($0).map(catalog.sources.contains) == true }, begin: beginCheck)
					} else { await SourcesViewModel.shared.fetchSources(rows, refresh: true) }
				}
			} catch { Logger.misc.error("Could not refresh publication inputs") }
		}
	}

	private func commitRevocation(_ reason: PublicationLedger.Revocation) {
		var saved: RevocationJournal?
		var canCheckpoint = true
		if !ready {
			do {
				if let disk = try Self.load(PublicationLedger.self, at:PublicationLedger.file), disk != committed {
					committed = disk
					ledger = disk
				}
				saved = try Self.load(RevocationJournal.self, at:RevocationJournal.file)
			} catch {
				canCheckpoint = false
				Logger.misc.error("Prior revocation state unavailable")
			}
		}
		let previous = ledger
		var record = journal.flatMap { $0.id != committed.lastAppliedRevocationID ? $0 : nil } ?? RevocationJournal()
		if let saved, saved.id != committed.lastAppliedRevocationID { record.merge(saved) }
		record.include(reason); journal = record; journalDirty = true
		record.apply(to:&ledger)
		if canCheckpoint {
			do { try record.save(); journalDirty = false }
			catch { Logger.misc.error("Scoped revocation journal pending") }
		}
		remove(Array(previous.owned.subtracting(ledger.owned)))
		if ready && !journalDirty { _ = flushRestrictions() }
		else if ready || (previous.widgetBinding != nil && ledger.widgetBinding == nil) { _ = reconcile() }
		objectWillChange.send()
	}

	private func pruneAcquisitions(_ catalog: PublicCatalog) throws {
		try PublicAcquisition.prune {
			let context = Storage.shared.context
			let ids = try context.fetch(Imported.fetchRequest()).map(\.uuid) + context.fetch(Signed.fetchRequest()).map(\.uuid)
			let known = ids.compactMap { $0.flatMap(UUID.init(uuidString:)) }
			guard known.count == ids.count, try PublicCatalog.committed().stamp == catalog.stamp else { throw CocoaError(.fileReadUnknown) }
			return (Set(known.map { $0.uuidString.lowercased() }), catalog.sources)
		}
	}
	private func revokeAll() {
		generation += 1
		lastAuthorityCut = revision
		ready = true
		commitRevocation(.all)
	}

	private static func unlink(_ file: URL) throws {
		do { try FileManager.default.removeItem(at:file) }
		catch let error as CocoaError where error.code == .fileNoSuchFile {}
	}

	@discardableResult private func reconcile() -> Bool {
		var clean = true
		if let file = UpdatesEnvelope.file {
			var kept: URL?
			do {
				if let selection = ledger.widgetBinding?.selection {
					kept = selection.payload(at:file)
					let valid: Bool
					do { valid = try UpdatesEnvelope.bound(selection,at:file,now:Date()) != nil }
					catch { try Self.unlink(file); throw error }
					if valid {
						if (try? Self.load(UpdatesEnvelope.Selection.self,at:file)) != selection {
							try PublicationFiles.write(JSONEncoder().encode(selection),at:file)
						}
					} else { kept = nil; try Self.unlink(file) }
				} else { try Self.unlink(file) }
			} catch { clean = false }
			do {
				let directory = file.deletingLastPathComponent()
				let files: [URL]
				do { files = try FileManager.default.contentsOfDirectory(at:directory, includingPropertiesForKeys:nil) }
				catch let e as CocoaError where e.code == .fileReadNoSuchFile { files = [] }
				for item in files where item != kept && item != file &&
					(item.lastPathComponent == "snapshot.json" || UUID(uuidString:item.deletingPathExtension().lastPathComponent) != nil) {
					do { try Self.unlink(item) } catch { clean = false }
				}
			} catch { clean = false; Logger.misc.error("Widget reconciliation pending") }
			WidgetCenter.shared.reloadTimelines(ofKind: UpdatesEnvelope.kind)
			WidgetCenter.shared.reloadTimelines(ofKind: "overview")
		}
		let previous = cleanup
		let recordID = journal?.id, legacyID = legacyCheckpoint?.transactionID
		cleanup = Task {
			await previous?.value
			let pending = await center.pendingNotificationRequests()
			let delivered = await center.deliveredNotifications().map(\.request)
			guard ready else { return }
			let owned = ledger.owned
			let obsolete = (pending + delivered).filter { req in
				guard LocalIntent.isScopeAlert(req.identifier) else { return false }
				if !owned.contains(req.identifier) { return true }
				guard let content = ledger.content(req.identifier) else { return true }
				return req.content.title != content.title || req.content.body != content.body
			}
			remove(obsolete.map(\.identifier))
			guard clean, committed == ledger, !journalDirty else { return }
			do {
				if let recordID, journal?.id == recordID, committed.lastAppliedRevocationID == recordID,
				   try Self.load(RevocationJournal.self,at:RevocationJournal.file)?.id == recordID {
					try Self.unlink(RevocationJournal.file); journal = nil
				}
				if let legacyID, try Self.load(PublicationCheckpoint.self,at:PublicationCheckpoint.file)?.transactionID == legacyID {
					try Self.unlink(PublicationCheckpoint.file); legacyCheckpoint = nil
				}
			} catch { Logger.misc.error("Publication reconciliation pending") }
		}
		return clean
	}

	private func remove(_ ids: [String]) {
		center.removePendingNotificationRequests(withIdentifiers: ids)
		center.removeDeliveredNotifications(withIdentifiers: ids)
	}

	func beginCheck() -> SourcesViewModel.Check {
		let epoch = generation
		revision += 1
		let check = revision
		return (deny: { [weak self] source in
			guard let self, check > self.lastAuthorityCut, let id = PublicSourceID(source), check >= self.settledAt[id, default: 0] else { return }
			self.settledAt[id] = check
			do { self.revoke(try PublicCatalog.committed().peers(of:id), at:check) } catch { self.revokeAll() }
		}, classificationFailed: { [weak self] in
			if self?.generation == epoch { self?.revokeAll() }
		}, settle: { [weak self] observations in
			guard let self else { return false }
			let previous = self.delivery
			let pendingCleanup = self.cleanup
			let gate = PublicationCommitGate()
			let job = Task {
				_ = await previous?.value
				await pendingCleanup?.value
				return await self.settle(observations, check: check, epoch: epoch, gate:gate)
			}
			self.delivery = job
			return await withTaskCancellationHandler { await job.value } onCancel: { gate.cancel(); job.cancel() }
		})
	}

	private func revoke(_ ids: Set<PublicSourceID>, at check: UInt64) {
		guard !ids.isEmpty else { return }
		for id in ids { settledAt[id] = max(check,settledAt[id,default:0]) }
		let active = !publishingSources.isDisjoint(with:ids)
		if active { denialRevision += 1 }
		guard !(ledger.deniedSources ?? []).isSuperset(of:ids) else { return }
		commitRevocation(.sources(ids))
	}

	private func settle(_ observations: [AltSource: SourceObservation], check: UInt64, epoch: UInt64, gate: PublicationCommitGate) async -> Bool {
		guard current(epoch) else { return false }
		do {
			if !ready || journal != nil || ledger != committed || legacyCheckpoint != nil {
				recover()
				await cleanup?.value
			}
			guard ready, current(epoch), legacyCheckpoint == nil else { return false }
			let catalog: PublicCatalog
			do { catalog = try PublicCatalog.committed() } catch { revokeAll(); return false }
			var accepted = [PublicSourceID: ASRepository]()
			if let previous = ledger.catalogStamp, previous != catalog.stamp {
				revokeAll()
				return false
			}
			var revoked = Set<PublicSourceID>()
			for (source, outcome) in observations {
				guard let id = PublicSourceID(source), catalog.sources.contains(id), check >= settledAt[id, default: 0] else { continue }
				settledAt[id] = check
				if case let .verifiedPublic(repo, path) = outcome, catalog.verifies(source, repository: repo, path: path) { accepted[id] = repo }
				else { let peers = catalog.peers(of:id); revoke(peers, at:check); revoked.formUnion(peers) }
			}
			for id in ledger.deniedSources ?? [] where !catalog.peers(of:id).isSubset(of:Set(accepted.keys)) { accepted[id] = nil }
			for id in revoked { accepted[id] = nil }
			restrictUpdates(catalog,library:try? PublicProjection.Library().stamp)
			guard flushRestrictions() || committed == ledger, !journalDirty, ledger == committed else { return false }
			guard let projection = try PublicProjection(catalog: catalog, listings: accepted, checked: Date()) else { return reconcile() && current(epoch) && revoked == catalog.sources }
			guard !Task.isCancelled else { return false }
			return try await publish(projection, catalog:catalog, complete: Set(accepted.keys).union(revoked) == catalog.sources, epoch: epoch,gate:gate)
		} catch { Logger.misc.error("Publication did not commit"); return false }
	}

	private func current(_ epoch: UInt64) -> Bool {
		epoch == generation && !Task.isCancelled
	}


	private func stageWidget(_ projection: PublicProjection, id: UUID, at file: URL) throws -> UpdatesEnvelope.Selection {
		let snapshot = UpdatesEnvelope(version: 1, lastChecked: projection.checked,
									  rows: projection.updates.prefix(UpdatesEnvelope.maxRows).map { .init(name: $0.name, version: $0.version, png: $0.png) },
									  count: projection.updates.count)
		let encoder = JSONEncoder()
		encoder.outputFormatting = .withoutEscapingSlashes
		let bytes = try encoder.encode(snapshot)
		guard UpdatesEnvelope.validated(bytes, now:Date()) != nil else { throw CocoaError(.fileWriteUnknown) }
		let selection = UpdatesEnvelope.Selection(version:1,id:id,digest:Data(SHA256.hash(data:bytes)))
		try PublicationFiles.write(bytes, at:selection.payload(at:file))
		return selection
	}

	private func publish(_ projection: PublicProjection, catalog: PublicCatalog, complete: Bool, epoch: UInt64, gate: PublicationCommitGate) async throws -> Bool {
		let authority = denialRevision
		publishingSources = Set(projection.feeds.keys)
		defer { publishingSources.removeAll() }
		let newsEnabled = PublicationConsent.Channel.news.enabled, updatesEnabled = PublicationConsent.Channel.updates.enabled
		let tx = UUID()
		let fresh = try? PublicProjection.Library().stamp
		let match = fresh != nil && fresh == projection.libraryStamp
		restrictUpdates(catalog,library:match ? fresh : nil)
		if committed != ledger { _ = flushRestrictions() }
		guard current(epoch), authority == denialRevision, ready, !journalDirty, committed == ledger,
			  newsEnabled == PublicationConsent.Channel.news.enabled, updatesEnabled == PublicationConsent.Channel.updates.enabled,
			  try PublicCatalog.committed().stamp == catalog.stamp else { reconcile(); return false }
		var next = ledger
		next.schema = 2; next.transactionID = tx; next.catalogStamp = catalog.stamp
		next.deniedSources?.subtract(projection.feeds.keys)
		next.observe(projection,newsEnabled:newsEnabled,updatesEnabled:complete && match && updatesEnabled,
					 background:UIApplication.shared.applicationState == .background)
		if complete {
			next.publishedSources = Set(projection.feeds.keys)
			if match, let file = UpdatesEnvelope.file, let stamp = fresh {
				next.widgetBinding = try .init(selection:stageWidget(projection,id:tx,at:file),libraryStamp:stamp)
			} else { next.widgetBinding = nil }
			next.updatesLibraryStamp = match && updatesEnabled ? fresh : nil
		}
		let removed = ledger.owned.subtracting(next.owned)
		let base = committed
		do {
			try next.save(gate:gate) {
				let live = try PublicProjection.Library().stamp
				guard ready, current(epoch), authority == denialRevision, !journalDirty, ledger == base, committed == base,
					  (live != nil && live == projection.libraryStamp) == match, try PublicCatalog.committed().stamp == catalog.stamp,
					  newsEnabled == PublicationConsent.Channel.news.enabled, updatesEnabled == PublicationConsent.Channel.updates.enabled
				else { throw CancellationError() }
			}
		} catch {
			restrictUpdates(catalog,library:try? PublicProjection.Library().stamp)
			_ = flushRestrictions()
			return false
		}
		committed = next; ledger = next
		remove(Array(removed) + [PublicationLedger.legacyUpdateID])
		let clean = reconcile()
		objectWillChange.send()
		var pending = next.stories.compactMap { token,intent in
			intent.phase == .pending && projection.feeds[intent.story.source] != nil ? "ryuksign.news." + token.uuidString : nil
		}.sorted()
		if complete, match, let intent = next.updateIntent, intent.phase == .pending { pending.append(intent.id) }
		return await drain(pending) && clean && !Task.isCancelled
	}

	private func authorizedIntent(_ id: String) -> Bool {
		guard ready, let catalog = try? PublicCatalog.committed(), ledger.catalogStamp == catalog.stamp else { return false }
		if case let .news(token) = LocalIntent.alert(id) { return resolve(token) != nil }
		guard ledger.updateIntent?.id == id else { return false }
		restrictUpdates(catalog,library:try? PublicProjection.Library().stamp)
		if ledger != committed { _ = flushRestrictions() }
		return ledger.updateIntent?.id == id
	}
	private func drain(_ pending: [String]) async -> Bool {
		var success = true
		for id in pending {
			guard !Task.isCancelled else { return false }
			guard UIApplication.shared.applicationState == .background else { return success }
			let requests = await center.pendingNotificationRequests()
			let delivered = await center.deliveredNotifications().map(\.request)
			let status = await center.notificationSettings().authorizationStatus
			guard !Task.isCancelled else { return false }
			guard UIApplication.shared.applicationState == .background, PublicationConsent.shared.allowed(status),
				  authorizedIntent(id), !journalDirty, committed == ledger,
				  let expected = ledger.content(id), expected.phase == .pending else { success = false; continue }
			if !(requests + delivered).contains(where:{ $0.identifier == id && $0.content.title == expected.title && $0.content.body == expected.body }) {
				let content = UNMutableNotificationContent()
				content.title = expected.title; content.body = expected.body; content.sound = .default
				do { try await center.add(.init(identifier:id,content:content,trigger:nil)) }
				catch { success = false; continue }
			}
			guard authorizedIntent(id), let latest = ledger.content(id), latest.title == expected.title, latest.body == expected.body
			else { remove([id]); success = false; continue }
			guard latest.phase == .pending else { continue }
			guard committed == ledger, !journalDirty else { success = false; continue }
			var ack = ledger
			if case let .news(token) = LocalIntent.alert(id) { ack.stories[token]?.phase = .accepted }
			else { ack.updateIntent?.phase = .accepted }
			do { try ack.save(); committed = ack; ledger = ack }
			catch { success = false }
		}
		return success
	}

	func schedule() {
		if !PublicationConsent.Channel.allCases.contains(where: \.enabled) {
			BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID)
			return
		}
		let request = BGAppRefreshTaskRequest(identifier: Self.taskID)
		request.earliestBeginDate = Date().addingTimeInterval(3600)
		do { try BGTaskScheduler.shared.submit(request) }
		catch { Logger.misc.error("Could not schedule update refresh: \(error.localizedDescription)") }
	}

	func refresh(_ task: BGAppRefreshTask) {
		let run = RefreshCompletion(task)
		task.expirationHandler = { run.expire() }
		run.start {
			self.schedule()
			do {
				guard PublicationConsent.Channel.allCases.contains(where: \.enabled) else { return false }
				let catalog = try PublicCatalog.committed()
				let rows = try Storage.shared.context.fetch(AltSource.fetchRequest()).filter { PublicSourceID($0).map(catalog.sources.contains) == true }
				return await SourcesViewModel.shared.backgroundCheck(rows, begin: self.beginCheck)
			} catch { return false }
		}
	}
}

private final class RefreshCompletion: @unchecked Sendable {
	private let lock = NSLock()
	private var task: BGAppRefreshTask?
	private var work: Task<Void, Never>?
	init(_ task: BGAppRefreshTask) { self.task = task }
	func start(_ operation: @escaping @MainActor () async -> Bool) {
		lock.withLock {
			guard task != nil else { return }
			work = Task { @MainActor in
				guard !Task.isCancelled else { return }
				finish(await operation())
			}
		}
	}
	func expire() { finish(false) }
	private func finish(_ success: Bool) {
		let completed = lock.withLock {
			defer { task = nil; work = nil }
			if !success { work?.cancel() }
			return task
		}
		completed?.setTaskCompleted(success: success)
	}
}
