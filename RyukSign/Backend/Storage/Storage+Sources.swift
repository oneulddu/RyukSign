//
//  Storage+Sources.swift
//  RyukSign
//
//  Created by samara on 12.04.2025.
//

import CoreData
import AltSourceKit
import OSLog
import UIKit.UIImpactFeedbackGenerator

// MARK: - Class extension: Sources
extension Storage {
	/// Retrieve sources in an array, we don't normally need this in swiftUI but we have it for the copy sources action
	func getSources() -> [AltSource] {
		let request: NSFetchRequest<AltSource> = AltSource.fetchRequest()
		return (try? context.fetch(request)) ?? []
	}
	
	func addSource(
		_ url: URL,
		name: String? = "Unknown",
		identifier: String,
		iconURL: URL? = nil,
		completion: @escaping (Error?) -> Void
	) {
		context.performAndWait {
			do {
				try requireReady()
				_ = try stageSource(url, name: name, identifier: identifier, iconURL: iconURL)
				try saveContext().get()
				UIImpactFeedbackGenerator(style: .light).impactOccurred()
				completion(nil)
			} catch {
				completion(error)
			}
		}
	}
	
	func addSource(
		_ url: URL,
		repository: ASRepository,
		id: String = "",
		completion: @escaping (Error?) -> Void
	) {
		addSource(
			url,
			name: repository.name,
			identifier: !id.isEmpty
						? id
						: (repository.id ?? url.absoluteString),
			iconURL: repository.currentIconURL,
			completion: completion
		)
	}

	private func stageSource(_ url: URL, name: String?, identifier: String, iconURL: URL?) throws -> AltSource {
		let request = AltSource.fetchRequest()
		request.predicate = NSPredicate(format: "identifier == %@ OR sourceURL == %@", identifier, url as NSURL)
		let matches = try context.fetch(request)
		if let row = matches.first {
			guard matches.count == 1, row.sourceURL.map(SourceURLPolicy.endpointKey) == SourceURLPolicy.endpointKey(url) else {
				throw CocoaError(.validationMultipleErrors)
			}
			return row
		}
		let row = AltSource(context: context)
		row.name = name
		row.identifier = identifier
		row.sourceURL = url
		row.date = Date()
		row.iconURL = iconURL
		row.provenance = SourceProvenance.ordinary.rawValue
		return row
	}

	private func stageRepositories(_ repos: [URL: ASRepository], verified: Bool) throws {
		let batch = repos.map { (url: $0.key, repo: $0.value, identifier: $0.value.id ?? $0.key.absoluteString) }
		if verified {
			var endpoints = [String: String]()
			for item in batch {
				let endpoint = SourceURLPolicy.endpointKey(item.url)
				if let claimed = endpoints.updateValue(endpoint, forKey: item.identifier), claimed != endpoint {
					throw CocoaError(.validationMultipleErrors)
				}
			}
			let request = AltSource.fetchRequest()
			request.predicate = NSPredicate(format: "identifier IN %@", Array(endpoints.keys))
			for row in try context.fetch(request) {
				guard let id = row.identifier, let url = row.sourceURL, endpoints[id] == SourceURLPolicy.endpointKey(url) else {
					throw CocoaError(.validationMultipleErrors)
				}
			}
		}
		for (url, repo, identifier) in batch {
			let row = try stageSource(url, name: repo.name, identifier: identifier, iconURL: repo.currentIconURL)
			if verified {
				guard let origin = PremiumOrigin(url) else { throw CocoaError(.validationMissingMandatoryProperty) }
				row.provenance = SourceProvenance.verifiedCatalog.rawValue
				let request = NonExportableOrigin.fetchRequest()
				request.predicate = NSPredicate(format: "origin == %@", origin.key)
				if try context.count(for: request) == 0 { NonExportableOrigin(context: context).origin = origin.key }
			}
		}
	}

	func addSources(repos: [URL: ASRepository]) throws {
		try context.performAndWait {
			try requireReady()
			do {
				try stageRepositories(repos, verified: false)
				try saveContext().get()
			} catch { context.rollback(); throw error }
		}
	}

	private func selector(in context: NSManagedObjectContext) throws -> PremiumAuthoritySelector? {
		let rows = try context.fetch(PremiumAuthoritySelector.fetchRequest())
		guard rows.count <= 1, rows.allSatisfy({ $0.transactionID.flatMap(UUID.init(uuidString:)) != nil }) else {
			throw CocoaError(.fileReadCorruptFile)
		}
		return rows.first
	}

	private func witnesses(in context: NSManagedObjectContext) throws -> Set<String> {
		let request = AltSource.fetchRequest()
		request.predicate = NSPredicate(format: "provenance == %@", SourceProvenance.verifiedCatalog.rawValue)
		return try Set(context.fetch(request).map { row in
			guard let origin = row.sourceURL.flatMap(PremiumOrigin.init) else { throw CocoaError(.fileReadCorruptFile) }
			return origin.key
		})
	}

	private func readCommitted<T>(_ body: (NSManagedObjectContext) throws -> T) throws -> T {
		try requireReady()
		guard !container.persistentStoreCoordinator.persistentStores.isEmpty else { throw CocoaError(.persistentStoreOpen) }
		let reader = container.newBackgroundContext()
		return try reader.performAndWait {
			try reader.setQueryGenerationFrom(.current)
			return try body(reader)
		}
	}
	func committedAuthorityRows() throws -> PremiumAuthority.Rows {
		try readCommitted { reader in
			try .init(transactionID: selector(in: reader)?.transactionID.flatMap(UUID.init(uuidString:)), witnesses: witnesses(in: reader))
		}
	}
	func hasOnboardingContent() throws -> Bool {
		try readCommitted { reader in
			let counts = try ["AltSource", "CertificatePair", "Imported", "Signed"].map { name in
				try reader.count(for: NSFetchRequest<NSFetchRequestResult>(entityName: name))
			}
			return counts.contains { $0 > 0 }
		}
	}
	func withClassifiedSources<T>(_ body: ([AltSource], Set<String>) -> T) throws -> T {
		try readCommitted { reader in
			let denied = try reader.fetch(NonExportableOrigin.fetchRequest()).map { row in
				guard let key = row.origin, URL(string: key).flatMap(PremiumOrigin.init)?.key == key else { throw CocoaError(.fileReadCorruptFile) }
				return key
			}
			return try body(reader.fetch(AltSource.fetchRequest()), Set(denied))
		}
	}

	private func changeAuthority(_ change: PremiumAuthority.Change, stage: () throws -> Void) throws {
		try context.performAndWait {
			try requireReady()
			do {
				let existing = try selector(in: context)
				let old = try PremiumAuthority.Rows(transactionID: existing?.transactionID.flatMap(UUID.init(uuidString:)), witnesses: witnesses(in: context))
				try stage()
				if case .remove = change, !context.deletedObjects.contains(where: {
					($0 as? AltSource)?.provenance == SourceProvenance.verifiedCatalog.rawValue
				}) {
					try saveContext().get()
					return
				}
				let next = UUID()
				(existing ?? PremiumAuthoritySelector(context: context)).transactionID = next.uuidString
				for row in context.insertedObjects { try row.validateForInsert() }
				for row in context.updatedObjects { try row.validateForUpdate() }
				for row in context.deletedObjects { try row.validateForDelete() }
				try PremiumAuthority.commit(change, before: old, transactionID: next, witnesses: witnesses(in: context)) {
					try saveContext().get()
				}
			} catch { context.rollback(); throw error }
		}
	}

	func activateSources(_ repos: [URL: ASRepository], catalogs: [URL], generation: UInt64, operationToken: UUID) throws {
		guard Set(repos.keys) == Set(catalogs) else { throw CocoaError(.validationMissingMandatoryProperty) }
		try changeAuthority(.activate(catalogs, generation: generation, operationToken: operationToken)) {
			try stageRepositories(repos, verified: true)
		}
	}

	func deleteSource(for source: AltSource) throws {
		try changeAuthority(.remove) { context.delete(source) }
	}

	func resetSources(verifiedOnly: Bool) throws {
		try changeAuthority(verifiedOnly ? .reset : .remove) {
			let request = AltSource.fetchRequest()
			if verifiedOnly {
				request.predicate = NSPredicate(format: "provenance == %@", SourceProvenance.verifiedCatalog.rawValue)
			}
			for source in try context.fetch(request) { context.delete(source) }
		}
	}

	func sourceExists(_ identifier: String) -> Bool {
		context.performAndWait {
			let fetchRequest: NSFetchRequest<AltSource> = AltSource.fetchRequest()
			fetchRequest.predicate = NSPredicate(format: "identifier == %@", identifier)

			do {
				let count = try context.count(for: fetchRequest)
				return count > 0
			} catch {
				Logger.misc.error("Error checking if repository exists: \(error)")
				return false
			}
		}
	}
}
