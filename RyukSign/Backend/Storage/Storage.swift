//
//  Persistence.swift
//  RyukSign
//
//  Created by samara on 10.04.2025.
//

import CoreData
import Foundation
import OSLog

// MARK: - Storage
final class Storage: ObservableObject {
	static let shared = Storage()
	let container: NSPersistentContainer
	@Published private(set) var isReady = false
	@Published private(set) var loadError: String?
	@Published var saveError: String?

	private let _name: String = "Feather"

	init(inMemory: Bool = false) {
		container = NSPersistentContainer(name: _name)

		if inMemory {
			container.persistentStoreDescriptions.first?.url =
				URL(fileURLWithPath: "/dev/null")
		}

		container.persistentStoreDescriptions.forEach { $0.shouldAddStoreAsynchronously = false }
		container.viewContext.automaticallyMergesChangesFromParent = true
		container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
		retryLoad()
	}
	
	var context: NSManagedObjectContext {
		container.viewContext
	}
	
	/// Completes on the context queue before callers may retire source files.
	@discardableResult
	func saveContext() -> Result<Void, Error> {
		context.performAndWait {
			do {
				try requireReady()
				if context.hasChanges { try context.save() }
				saveError = nil
				return .success(())
			} catch {
				context.rollback()
				saveError = error.localizedDescription
				Logger.misc.error("CoreData save failed: \(error.localizedDescription)")
				return .failure(error)
			}
		}
	}

	func requireReady() throws {
		guard isReady else {
			throw NSError(domain: "RyukSign.Storage", code: 1, userInfo: [
				NSLocalizedDescriptionKey: "The library could not be opened. Your files have been kept. Please retry opening the library."
			])
		}
	}
	
	func clearContext<T: NSManagedObject>(request: NSFetchRequest<T>) {
		context.performAndWait {
			guard isReady else { return }
			let deleteRequest = NSBatchDeleteRequest(fetchRequest: (request as? NSFetchRequest<NSFetchRequestResult>)!)
			_ = try? context.execute(deleteRequest)
		}
	}
	
	func countContent<T: NSManagedObject>(for type: T.Type) -> String {
		let request = T.fetchRequest()
		return "\((try? context.count(for: request)) ?? 0)"
	}

	func retryLoad() {
		guard !isReady else { return }
		loadError = nil
		if container.persistentStoreCoordinator.persistentStores.isEmpty {
			container.loadPersistentStores { _, error in
				self.loadError = error?.localizedDescription
			}
		}
		guard loadError == nil else { return }
		do {
			try context.performAndWait {
				try _migrateSortIndexIfNeeded()
				try _migrateCertificateSortIndexIfNeeded()
			}
			isReady = true
		} catch {
			context.rollback()
			loadError = error.localizedDescription
		}
	}

	// Backfills sortIndex from the old date-desc order so manual reordering starts stable
	private func _migrateSortIndexIfNeeded() throws {
		let key = "feather.sortIndexMigrated"
		guard !UserDefaults.standard.bool(forKey: key) else { return }

		let signedRequest: NSFetchRequest<Signed> = Signed.fetchRequest()
		signedRequest.sortDescriptors = [NSSortDescriptor(keyPath: \Signed.date, ascending: false)]
		do {
			let apps = try context.fetch(signedRequest)
			for (index, app) in apps.enumerated() { app.sortIndex = Int32(index) }
		}

		let importedRequest: NSFetchRequest<Imported> = Imported.fetchRequest()
		importedRequest.sortDescriptors = [NSSortDescriptor(keyPath: \Imported.date, ascending: false)]
		do {
			let apps = try context.fetch(importedRequest)
			for (index, app) in apps.enumerated() { app.sortIndex = Int32(index) }
		}

		if context.hasChanges { try context.save() }
		UserDefaults.standard.set(true, forKey: key)
	}

	// Backfills CertificatePair.sortIndex from the legacy date-desc order and resolves legacy index selections to UUIDs first.
	private func _migrateCertificateSortIndexIfNeeded() throws {
		let key = "feather.certSortIndexMigrated"
		guard !UserDefaults.standard.bool(forKey: key) else { return }

		let certRequest: NSFetchRequest<CertificatePair> = CertificatePair.fetchRequest()
		certRequest.sortDescriptors = [
			NSSortDescriptor(keyPath: \CertificatePair.date, ascending: false),
			NSSortDescriptor(keyPath: \CertificatePair.uuid, ascending: true)
		]
		let certs = try context.fetch(certRequest)

		if UserDefaults.standard.string(forKey: Storage.selectedCertUUIDKey) == nil {
			let selectedIdx = UserDefaults.standard.integer(forKey: Storage.selectedCertIndexKey)
			if certs.indices.contains(selectedIdx), let uuid = certs[selectedIdx].uuid {
				UserDefaults.standard.set(uuid, forKey: Storage.selectedCertUUIDKey)
			}
		}

		if UserDefaults.standard.string(forKey: Storage.selfUpdateCertUUIDKey) == nil,
		   UserDefaults.standard.object(forKey: Storage.selfUpdateCertIndexKey) != nil {
			let selfUpdateIdx = UserDefaults.standard.integer(forKey: Storage.selfUpdateCertIndexKey)
			if selfUpdateIdx >= 0, certs.indices.contains(selfUpdateIdx), let uuid = certs[selfUpdateIdx].uuid {
				UserDefaults.standard.set(uuid, forKey: Storage.selfUpdateCertUUIDKey)
			}
		}

		for (index, cert) in certs.enumerated() {
			cert.sortIndex = Int32(index)
		}

		if context.hasChanges { try context.save() }
		UserDefaults.standard.set(true, forKey: key)
	}
}
