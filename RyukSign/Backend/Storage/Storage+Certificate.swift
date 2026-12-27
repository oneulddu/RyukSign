//
//  Storage+Certificate.swift
//  RyukSign
//
//  Created by samara on 16.04.2025.
//

import CoreData
import UIKit.UIImpactFeedbackGenerator
import Zsign

// MARK: - Class extension: certificate
extension Storage {
	static let selectedCertIndexKey = "feather.selectedCert"
	static let selectedCertUUIDKey = "feather.selectedCertUUID"
	static let selfUpdateCertIndexKey = "Feather.selfUpdateCertIndex"
	static let selfUpdateCertUUIDKey = "Feather.selfUpdateCertUUID"

	func addCertificate(
		uuid: String,
		password: String? = nil,
		nickname: String? = nil,
		ppq: Bool = false,
		expiration: Date,
		isDefault: Bool = false,
		completion: @escaping (Error?) -> Void
	) {
		context.performAndWait {
			let before = getAllCertificates()
			let previousSelectedUUID = _resolvedSelectedUUID(in: before)
			let previousSelfUpdateUUID = _resolvedSelfUpdateUUID(in: before)

			let new = CertificatePair(context: context)
			new.uuid = uuid
			new.date = Date()
			new.password = password
			new.ppQCheck = ppq
			new.expiration = expiration
			new.nickname = nickname
			new.isDefault = isDefault
			new.sortIndex = _nextCertificateSortIndex()

			switch saveContext() {
			case .success:
				let after = getAllCertificates()
				if let previousSelectedUUID {
					_applySelectedUUID(previousSelectedUUID, in: after)
				} else {
					_applySelectedUUID(uuid, in: after)
				}
				if let previousSelfUpdateUUID {
					_applySelfUpdateUUID(previousSelfUpdateUUID, in: after)
				}
				revokagedCertificate(for: new)
				CertificateReminders.reschedule()
				UIImpactFeedbackGenerator(style: .light).impactOccurred()
				completion(nil)
			case .failure(let error):
				completion(error)
			}
		}
	}

	func deleteCertificate(for cert: CertificatePair) {
		context.performAndWait {
			guard isReady else { return }
			let before = getAllCertificates()
			let selectedUUID = _resolvedSelectedUUID(in: before)
			let selfUpdateUUID = _resolvedSelfUpdateUUID(in: before)
			let deletedUUID = cert.uuid
			let url = getUuidDirectory(for: cert)
			context.delete(cert)
			guard case .success = saveContext() else { return }
			if let url { try? FileManager.default.removeItem(at: url) }
			CertificateReminders.reschedule()
			let after = getAllCertificates()
			if selectedUUID == deletedUUID {
				_applySelectedUUID(after.first?.uuid, in: after)
			} else {
				_applySelectedUUID(selectedUUID, in: after)
			}
			if selfUpdateUUID == deletedUUID {
				_applySelfUpdateUUID(nil, in: after)
			} else if let selfUpdateUUID {
				_applySelfUpdateUUID(selfUpdateUUID, in: after)
			}
		}
	}

	func getCertificate(for index: Int) -> CertificatePair? {
		let fetchRequest: NSFetchRequest<CertificatePair> = CertificatePair.fetchRequest()
		fetchRequest.sortDescriptors = CertificatePair.sortDescriptors

		guard
			let results = try? context.fetch(fetchRequest),
			index >= 0 && index < results.count
		else {
			return nil
		}

		return results[index]
	}

	func getCertificate(byUUID uuid: String?) -> CertificatePair? {
		guard let uuid, !uuid.isEmpty else { return nil }
		return getAllCertificates().first { $0.uuid == uuid }
	}

	func selectedCertificate() -> CertificatePair? {
		let certs = getAllCertificates()
		guard !certs.isEmpty else { return nil }
		if let uuid = UserDefaults.standard.string(forKey: Self.selectedCertUUIDKey), !uuid.isEmpty,
		   let match = certs.first(where: { $0.uuid == uuid }) {
			return match
		}
		let index = UserDefaults.standard.integer(forKey: Self.selectedCertIndexKey)
		if certs.indices.contains(index) {
			if let uuid = certs[index].uuid {
				UserDefaults.standard.set(uuid, forKey: Self.selectedCertUUIDKey)
			}
			return certs[index]
		}
		return nil
	}

	func selectedCertificateIndex(in certs: [CertificatePair]? = nil) -> Int {
		let list = certs ?? getAllCertificates()
		if let uuid = UserDefaults.standard.string(forKey: Self.selectedCertUUIDKey), !uuid.isEmpty,
		   let idx = list.firstIndex(where: { $0.uuid == uuid }) {
			return idx
		}
		let index = UserDefaults.standard.integer(forKey: Self.selectedCertIndexKey)
		return list.indices.contains(index) ? index : 0
	}

	func setSelectedCertificate(uuid: String?) {
		let certs = getAllCertificates()
		_applySelectedUUID(uuid, in: certs)
	}

	func setSelectedCertificate(index: Int) {
		let certs = getAllCertificates()
		let uuid = certs.indices.contains(index) ? certs[index].uuid : nil
		_applySelectedUUID(uuid, in: certs)
	}

	var selfUpdateCertificateUUID: String? {
		if let uuid = UserDefaults.standard.string(forKey: Self.selfUpdateCertUUIDKey), !uuid.isEmpty {
			return uuid
		}
		let idx = UserDefaults.standard.integer(forKey: Self.selfUpdateCertIndexKey)
		if idx >= 0, let cert = getCertificate(for: idx), let uuid = cert.uuid {
			UserDefaults.standard.set(uuid, forKey: Self.selfUpdateCertUUIDKey)
			return uuid
		}
		return nil
	}

	func selfUpdateCertificate() -> CertificatePair? {
		if let uuid = selfUpdateCertificateUUID, let match = getCertificate(byUUID: uuid) {
			return match
		}
		return selectedCertificate()
	}

	func setSelfUpdateCertificate(uuid: String?) {
		let certs = getAllCertificates()
		_applySelfUpdateUUID(uuid, in: certs)
	}
	
	func revokagedCertificate(for cert: CertificatePair) {
		guard !cert.revoked else { return }
		
		Zsign.checkRevokage(
			provisionPath: self.getFile(.provision, from: cert)?.path ?? "",
			p12Path: self.getFile(.certificate, from: cert)?.path ?? "",
			p12Password: cert.password ?? ""
		) { (status, _, _) in
			if status == 1 {
				DispatchQueue.main.async {
					cert.revoked = true
					self.saveContext()
				}
			}
		}
	}
	
	enum FileRequest: String {
		case certificate = "p12"
		case provision = "mobileprovision"
	}
	
	func getFile(_ type: FileRequest, from cert: CertificatePair) -> URL? {
		guard let url = getUuidDirectory(for: cert) else {
			return nil
		}
		
		return FileManager.default.getPath(in: url, for: type.rawValue)
	}
	
	func getProvisionFileDecoded(for cert: CertificatePair) -> Certificate? {
		guard let url = getFile(.provision, from: cert) else {
			return nil
		}
		
		let read = CertificateReader(url)
		return read.decoded
	}
	
	func getUuidDirectory(for cert: CertificatePair) -> URL? {
		guard let uuid = cert.uuid else {
			return nil
		}
		
		return FileManager.default.certificates(uuid)
	}
	
	func getAllCertificates() -> [CertificatePair] {
		let fetchRequest: NSFetchRequest<CertificatePair> = CertificatePair.fetchRequest()
		fetchRequest.sortDescriptors = CertificatePair.sortDescriptors
		return (try? context.fetch(fetchRequest)) ?? []
	}

	@discardableResult
	func moveCertificates(fromOffsets source: IndexSet, toOffset destination: Int) -> [CertificatePair] {
		context.performAndWait {
			var certs = getAllCertificates()
			let selectedUUID = _resolvedSelectedUUID(in: certs)
			let selfUpdateUUID = _resolvedSelfUpdateUUID(in: certs)

			let moving = source.sorted().compactMap { certs.indices.contains($0) ? certs[$0] : nil }
			let adjustedDestination = destination - source.filter { $0 < destination }.count
			for idx in source.sorted(by: >) where certs.indices.contains(idx) {
				certs.remove(at: idx)
			}
			certs.insert(contentsOf: moving, at: max(0, min(adjustedDestination, certs.count)))
			for (index, cert) in certs.enumerated() {
				cert.sortIndex = Int32(index)
			}
			saveContext()

			_applySelectedUUID(selectedUUID, in: certs)
			if let selfUpdateUUID {
				_applySelfUpdateUUID(selfUpdateUUID, in: certs)
			}
			return certs
		}
	}

	private func _resolvedSelectedUUID(in certs: [CertificatePair]) -> String? {
		if let uuid = UserDefaults.standard.string(forKey: Self.selectedCertUUIDKey), !uuid.isEmpty,
		   certs.contains(where: { $0.uuid == uuid }) {
			return uuid
		}
		let idx = UserDefaults.standard.integer(forKey: Self.selectedCertIndexKey)
		return certs.indices.contains(idx) ? certs[idx].uuid : nil
	}

	private func _resolvedSelfUpdateUUID(in certs: [CertificatePair]) -> String? {
		if let uuid = UserDefaults.standard.string(forKey: Self.selfUpdateCertUUIDKey), !uuid.isEmpty,
		   certs.contains(where: { $0.uuid == uuid }) {
			return uuid
		}
		let idx = UserDefaults.standard.integer(forKey: Self.selfUpdateCertIndexKey)
		if idx >= 0, certs.indices.contains(idx) {
			return certs[idx].uuid
		}
		return nil
	}

	private func _applySelectedUUID(_ uuid: String?, in certs: [CertificatePair]) {
		if let uuid, !uuid.isEmpty, let idx = certs.firstIndex(where: { $0.uuid == uuid }) {
			UserDefaults.standard.set(uuid, forKey: Self.selectedCertUUIDKey)
			UserDefaults.standard.set(idx, forKey: Self.selectedCertIndexKey)
		} else {
			UserDefaults.standard.removeObject(forKey: Self.selectedCertUUIDKey)
			UserDefaults.standard.set(0, forKey: Self.selectedCertIndexKey)
		}
	}

	private func _applySelfUpdateUUID(_ uuid: String?, in certs: [CertificatePair]) {
		if let uuid, !uuid.isEmpty, let idx = certs.firstIndex(where: { $0.uuid == uuid }) {
			UserDefaults.standard.set(uuid, forKey: Self.selfUpdateCertUUIDKey)
			UserDefaults.standard.set(idx, forKey: Self.selfUpdateCertIndexKey)
		} else {
			UserDefaults.standard.removeObject(forKey: Self.selfUpdateCertUUIDKey)
			UserDefaults.standard.set(-1, forKey: Self.selfUpdateCertIndexKey)
		}
	}

	private func _nextCertificateSortIndex() -> Int32 {
		let request: NSFetchRequest<CertificatePair> = CertificatePair.fetchRequest()
		request.sortDescriptors = CertificatePair.sortDescriptors
		request.fetchLimit = 1
		return ((try? context.fetch(request))?.first?.sortIndex ?? 1) - 1
	}
}

extension CertificatePair {
	static let sortDescriptors = [
		NSSortDescriptor(keyPath: \CertificatePair.sortIndex, ascending: true),
		NSSortDescriptor(keyPath: \CertificatePair.date, ascending: false),
		NSSortDescriptor(keyPath: \CertificatePair.uuid, ascending: true)
	]
}

extension Collection where Element == CertificatePair {
	func selected(_ uuid: String?) -> CertificatePair? {
		first { $0.uuid == uuid } ?? first
	}
}
