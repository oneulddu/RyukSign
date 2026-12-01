import Foundation

@MainActor final class RemoteControlLibrary {
	private let storage = Storage.shared
	private struct Job {
		let id = UUID()
		var status = "running"
		var result: String?
	}
	private var jobs: [Job] = []
	weak var upload: RemoteUpload?

	func apps() -> [[String: Any]] {
		storage.getAllApps().compactMap {
			guard let uuid = $0.uuid else { return nil }
			return ["uuid": uuid, "name": $0.name ?? "", "bundleId": $0.identifier ?? "",
					"version": $0.version ?? "", "signed": storage.getCertificate(from: $0) != nil]
		}
	}

	func certificates() -> [[String: Any]] {
		storage.getAllCertificates().compactMap {
			guard let uuid = $0.uuid else { return nil }
			return ["uuid": uuid, "nickname": $0.nickname ?? "", "expiration": $0.expiration?.formatted(.iso8601) as Any, "revoked": $0.revoked]
		}
	}

	// AltSource has no UUID attribute. Its permanent Core Data identity survives renames and launches.
	private func sourceID(_ source: AltSource) -> UUID {
		let bytes = RemoteSecret.digest(source.objectID.uriRepresentation().absoluteString)
		return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
	}

	func sources() -> [[String: Any]] {
		storage.getSources().map { source in
			let origin = source.sourceURL.flatMap { SourceURLPolicy.webURL($0.absoluteString) }.flatMap { url -> String? in
				var parts = URLComponents()
				parts.scheme = url.scheme?.lowercased()
				parts.host = url.host
				if url.port != (parts.scheme == "https" ? 443 : 80) { parts.port = url.port }
				return parts.string
			}
			return ["uuid": sourceID(source).uuidString, "name": source.name ?? "", "url": origin as Any]
		}
	}

	func status(id: UUID) throws -> [String: Any] {
		guard let job = jobs.first(where: { $0.id == id }) else { throw RemoteFailure(404) }
		return ["jobId": id.uuidString, "status": job.status, "result": job.result as Any]
	}

	func requireIdle() throws {
		guard upload == nil, !jobs.contains(where: { $0.status == "running" }) else { throw RemoteFailure(409) }
	}

	private func submit(_ start: (@escaping (Bool, String?) -> Void) -> Void) throws -> [String: Any] {
		try requireIdle()
		let job = Job()
		if jobs.count == 32 { jobs.removeFirst() }
		jobs.append(job)
		start { success, result in
			guard let i = self.jobs.firstIndex(where: { $0.id == job.id }) else { return }
			self.jobs[i].status = success ? "succeeded" : "failed"
			self.jobs[i].result = result
		}
		return ["jobId": job.id.uuidString]
	}

	private func app(_ id: UUID) throws -> AppInfoPresentable {
		guard let app = storage.getAllApps().first(where: { $0.uuid.flatMap(UUID.init(uuidString:)) == id }) else { throw RemoteFailure(404) }
		return app
	}

	func sign(id: UUID, fields: [String: String]) throws -> [String: Any] {
		guard Set(fields.keys).isSubset(of: ["certificateUuid", "signingOption"]) else { throw RemoteFailure(400) }
		let app = try app(id)
		var options = Options.batchBase.resolved(for: app)
		let certificate: CertificatePair?
		switch fields["signingOption"] ?? "default" {
		case "default":
			options.signingOption = .default
			if let uuid = fields["certificateUuid"] {
				certificate = storage.getAllCertificates().first { $0.uuid?.caseInsensitiveCompare(uuid) == .orderedSame }
			} else { certificate = storage.selectedCertificate() }
			guard certificate != nil else { throw RemoteFailure(400) }
		case "onlyModify":
			guard fields["certificateUuid"] == nil else { throw RemoteFailure(400) }
			options.signingOption = .onlyModify
			certificate = nil
		default: throw RemoteFailure(400)
		}
		return try submit { finish in
			FR.signPackageFile(app, using: options, icon: nil, certificate: certificate) { result in
				switch result {
				case .success(let signed): finish(true, signed.uuid)
				case .failure: finish(false, nil)
				}
			}
		}
	}

	func importPackage(file: URL) throws -> [String: Any] {
		try submit { finish in
			FR.handlePackageFile(file, policy: .remoteCLI) { result in
				defer { try? FileManager.default.removeItem(at: file) }
				switch result {
				case .success(let app): finish(true, app.uuid)
				case .failure: finish(false, nil)
				}
			}
		}
	}

	func addSource(url: URL) throws -> [String: Any] {
		try submit { finish in
			FR.handleSource(url.absoluteString, showAlerts: false, allowGitHubRepository: false) { result in
				switch result {
				case .success: finish(true, nil)
				case .failure: finish(false, nil)
				}
			}
		}
	}

	func deleteSource(id: UUID) throws {
		try requireIdle()
		guard let source = storage.getSources().first(where: { sourceID($0) == id }) else { throw RemoteFailure(404) }
		try storage.deleteSource(for: source)
	}

	func deleteApp(id: UUID) throws {
		try requireIdle()
		storage.deleteApp(for: try app(id))
		guard (try? app(id)) == nil else { throw RemoteFailure(500) }
	}

	func install(id: UUID) throws {
		try requireIdle()
		let app = try app(id)
		// Modify-only outputs are also Signed rows, but have no signing certificate.
		guard storage.getCertificate(from: app) != nil else { throw RemoteFailure(409) }
		InstallQueue.shared.enqueue(app)
	}
}
