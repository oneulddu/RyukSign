//
//  FR.swift
//  RyukSign
//
//  Created by samara on 22.04.2025.
//

import Foundation.NSURL
import UIKit.UIImage
import ZsignC
import ZIPFoundation
import NimbleJSON
import AltSourceKit
import IDeviceSwift
import OSLog

enum FR {
	@discardableResult static func handlePackageFile(
		_ ipa: URL,
		policy: ArchiveImportPolicy,
		download: Download? = nil,
		replaceOlderEligible: Bool = false,
		completion: @escaping (Result<AppInfoPresentable, Error>) -> Void
	) -> Task<Void, Never> {
		Task.detached {
			let handler = AppFileHandler(file: ipa, policy: policy, download: download)
			
			do {
				try Task.checkCancellation()
				try await handler.copy()
				try Task.checkCancellation()
				try await handler.extract()
				try Task.checkCancellation()
				try await handler.move()
				try Task.checkCancellation()
				let app = try await handler.register(replaceOlderEligible: replaceOlderEligible)
				try? await handler.clean()
				await MainActor.run {
					completion(.success(app))
				}
			} catch {
				try? await handler.clean()
				await MainActor.run {
					if let notice = error as? VerificationNotice {
						let presented = VerificationWarningView.present(notice)
						download?.verificationExplanationPresented = presented
					}
					completion(.failure(error))
				}
			}
		}
	}
	
	static func signPackageFile(
		_ app: AppInfoPresentable,
		using options: Options,
		icon: UIImage?,
		certificate: CertificatePair?,
		completion: @escaping (Result<Signed, Error>) -> Void
	) {
		Task { @MainActor in
			completion(await signPackageFile(app, using: options, icon: icon, certificate: certificate, isCancelled: { false }))
		}
	}

	@MainActor static func signPackageFile(
		_ app: AppInfoPresentable,
		using options: Options,
		icon: UIImage?,
		certificate: CertificatePair?,
		replacesScratchInput: Bool = false,
		isCancelled: () -> Bool,
		onSigned: (Signed) -> Void = { _ in }
	) async -> Result<Signed, Error> {
		let log = SigningLog.shared
		log.reset()
		let name = app.name ?? .localized("app")
		log.info(.localized("Preparing to sign %@", arguments: name))
		let issues = await AppCompatibility.issues(for: app, certificate: certificate, options: options)
		let blocking = issues.filter { $0.isBlocking(for: options.signingOption) }
		if !blocking.isEmpty {
			let error = AppCompatibilityError(issues: blocking)
			log.error(error.localizedDescription)
			return .failure(error)
		}
		for warning in issues { log.info(warning.message) }

		let keepAlive = BackgroundTaskManager(
			taskName: "Signing",
			expirationTitle: .localized("Signing continuing"),
			expirationBody: .localized("The signing will continue when you reopen the app")
		)
		keepAlive.start()
		defer { keepAlive.stop() }

		let handler = SigningHandler(app: app, options: options)
		handler.appCertificate = options.signingOption == .default ? certificate : nil
		handler.appIcon = icon

		do {
			try await handler.copy()
			try await handler.modify()
		} catch {
			try? await handler.clean()
			log.error(error.localizedDescription)
			return .failure(error)
		}

		try? await handler.clean()
		guard !Task.isCancelled, !isCancelled() else { return .failure(CancellationError()) }
		guard let signed = handler.signedApp else { return .failure(SigningFileHandlerError.appNotFound) }
		if replacesScratchInput || LibraryReplacement.signingIsDurable(app) {
			handler.commitDurableOutput(signed)
		}
		onSigned(signed)
		log.success(.localized("Signed successfully"))
		return .success(signed)
	}
	
	static func handleCertificateFiles(
		p12URL: URL,
		provisionURL: URL,
		p12Password: String,
		certificateName: String = "",
		isDefault: Bool = false,
		completion: @escaping (Error?) -> Void
	) {
		Task.detached {
			let handler = CertificateFileHandler(
				key: p12URL,
				provision: provisionURL,
				password: p12Password,
				nickname: certificateName.isEmpty ? nil : certificateName,
				isDefault: isDefault
			)
			
			do {
				try await handler.copy()
				try await handler.addToDatabase()
				await MainActor.run {
					completion(nil)
				}
			} catch {
				await MainActor.run {
					completion(error)
				}
			}
		}
	}
	
	static func checkPasswordForCertificate(
		for key: URL,
		with password: String,
		using provision: URL
	) -> Bool {
		defer {
			password_check_fix_free(provision.path)
		}
		
		password_check_fix(provision.path)
		
		if (!p12_password_check(key.path, password)) {
			return false
		}
		
		return true
	}
	
	static func movePairing(_ url: URL) {
		let fileManager = FileManager.default
		let dest = URL.documentsDirectory.appendingPathComponent("pairingFile.plist")
		
		try? fileManager.removeFileIfNeeded(at: dest)
		
		try? fileManager.copyItem(at: url, to: dest)
		
		HeartbeatManager.shared.start(true)
	}
	
	static func downloadSSLCertificates(completion: @escaping (Bool) -> Void) {
		let generator = UINotificationFeedbackGenerator()
		generator.prepare()

		_fetchSSLCertificates { success in
			if success { generator.notificationOccurred(.success) }
			completion(success)
		}
	}

	static func refreshSSLCertificatesIfStale() {
		DispatchQueue.global(qos: .utility).async {
			let checkedAt = UserDefaults.standard.object(forKey: _sslCheckedKey) as? Date ?? .distantPast
			let expiry = ServerInstaller.certificatePair().map { ServerInstaller.certificateExpiry($0.crt) } ?? .distantPast
			guard
				Date().timeIntervalSince(checkedAt) > 24 * 60 * 60
				|| expiry < Date().addingTimeInterval(14 * 24 * 60 * 60)
			else {
				return
			}

			_fetchSSLCertificates { success in
				if !success { FileLogger.error("SSL certificate refresh failed", category: "install") }
			}
		}
	}

	private static let _sslCheckedKey = "RyukSign.sslCheckedAt"

	private static func _fetchSSLCertificates(completion: @escaping (Bool) -> Void) {
		NBFetchService().fetch(from: "https://ryuksign-install.ryuksign.workers.dev/pack.json") { (result: Result<ServerView.ServerPackModel, Error>) in
			guard
				case .success(let pack) = result,
				ServerInstaller.certificateExpiry(pem: pack.cert) > Date()
			else {
				completion(false)
				return
			}

			do {
				try FileManager.forceWrite(content: pack.key, to: "server.pem")
				try FileManager.forceWrite(content: [pack.cert, pack.ca].joined(separator: "\n"), to: "server.crt")
				try FileManager.forceWrite(content: pack.info.domains.commonName, to: "commonName.txt")
				UserDefaults.standard.set(Date(), forKey: _sslCheckedKey)
				completion(true)
			} catch {
				completion(false)
			}
		}
	}
	
	@MainActor static func handleSource(
		_ urlString: String,
		showAlerts: Bool = true,
		allowGitHubRepository: Bool = true,
		completion: @escaping (Result<String, Error>) -> Void
	) {
		func finish(_ result: Result<String, Error>) {
			if showAlerts, case .failure(let error) = result {
				Toast.error(error.localizedDescription, duration: .sticky)
			}
			completion(result)
		}

		do {
			let input = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
			if allowGitHubRepository, let repository = try? GitHubRepository(input) {
				try GitHubSources.shared.add(repository)
				finish(.success(repository.id))
				return
			}
			guard let url = URL(string: input), url.scheme != nil else { throw RepositoryError.invalidURL }
			let requests = try SourcesViewModel.sourceRequests(url)
			Task {
				do {
					let repository = try await requests.fetch(ASRepository.self).value
					guard SourcesViewModel.shared.isCurrent(requests.context, for: url) else {
						throw URLError(.userCancelledAuthentication)
					}
					let id = repository.id ?? url.absoluteString
					guard !Storage.shared.sourceExists(id) else { throw RepositoryError.alreadyAdded }
					Storage.shared.addSource(url, repository: repository, id: id) { error in
						if let error { finish(.failure(error)) }
						else { finish(.success(repository.name ?? url.absoluteString)) }
					}
				} catch {
					finish(.failure(error))
				}
			}
		} catch {
			finish(.failure(error))
		}
	}
	
	static func exportCertificateAndOpenUrl(using template: String) {
		// Helper that performs the export for a given certificate
		func performExport(for certificate: CertificatePair) {
			guard
				let certificateKeyFile = Storage.shared.getFile(.certificate, from: certificate),
				let certificateKeyFileData = try? Data(contentsOf: certificateKeyFile)
			else {
				return
			}
			
			let base64encodedCert = certificateKeyFileData.base64EncodedString()
			
			var allowedQueryParamAndKey = NSCharacterSet.urlQueryAllowed
			allowedQueryParamAndKey.remove(charactersIn: ";/?:@&=+$, ")
			
			guard let encodedCert = base64encodedCert.addingPercentEncoding(withAllowedCharacters: allowedQueryParamAndKey) else {
				return
			}
			
			let urlStr = template
				.replacingOccurrences(of: "$(BASE64_CERT)", with: encodedCert)
				.replacingOccurrences(of: "$(PASSWORD)", with: certificate.password ?? "")
			
			guard let callbackUrl = URL(string: urlStr) else {
				return
			}
			
			UIApplication.shared.open(callbackUrl)
		}
		
		let certificates = Storage.shared.getAllCertificates()
		guard !certificates.isEmpty else { return }
		
		DispatchQueue.main.async {
			var selectionActions: [UIAlertAction] = []
			
			for cert in certificates {
				var title: String
				let decoded = Storage.shared.getProvisionFileDecoded(for: cert)
				
				title = cert.nickname ?? decoded?.Name ?? .localized("Unknown")
				
				if let getTaskAllow = decoded?.Entitlements?["get-task-allow"]?.value as? Bool, getTaskAllow == true {
					title = "🐞 \(title)"
				}
				
				let selectAction = UIAlertAction(title: title, style: .default) { _ in
					performExport(for: cert)
				}
				selectionActions.append(selectAction)
			}
			
			UIAlertController.showAlertWithCancel(
				title: .localized("Export Certificate"),
				message: .localized("Do you want to export your certificate to an external app? That app will be able to sign apps using your certificate."),
				style: .alert,
				actions: selectionActions
			)
		}
	}

	@MainActor
	static func fetchRepositories(from urls: [URL]) async -> [CatalogFetch] {
		return await withTaskGroup(of: CatalogFetch?.self) { group in
			for url in urls {
				guard let requests = try? SourcesViewModel.sourceRequests(url) else { continue }
				group.addTask {
					do {
						let repo = try await requests.fetch(ASRepository.self).value
						return CatalogFetch(url: url, data: repo, context: requests.context)
					} catch {
						Logger.misc.error("Failed to fetch catalog from \(url.host ?? "", privacy: .public)")
						return nil
					}
				}
			}

			var results: [CatalogFetch] = []
			for await result in group { if let result { results.append(result) } }
			return results.filter(\.isCurrent)
		}
	}
}
