//
//  ZsignHandler.swift
//  RyukSign
//
//  Created by samara on 17.04.2025.
//

import Foundation
import Zsign
import UIKit

final class ZsignHandler {
	private var _appUrl: URL
	private var _options: Options
	private var _certificate: CertificatePair?
	private let _profile: ProvisioningProfile?
	private let _extensionProfiles: [String: (provision: String, entitlements: String)]
	
	init(
		appUrl: URL,
		options: Options = OptionsManager.shared.options,
		cert: CertificatePair? = nil,
		profile: ProvisioningProfile? = nil,
		extensionProfiles: [String: (provision: String, entitlements: String)] = [:]
	) {
		self._appUrl = appUrl
		self._options = options
		self._certificate = cert
		self._profile = profile
		self._extensionProfiles = extensionProfiles
	}
	
	func disinject() async throws {
		guard !_options.disInjectionFiles.isEmpty else {
			return
		}
		
		SigningLog.shared.info(.localized("Removing injected dylibs"))

		let execPath = try SigningBundleFiles.executable(in: _appUrl).path

		if !Zsign.removeDylibs(appExecutable: execPath, using: _options.disInjectionFiles) {
			throw SigningFileHandlerError.disinjectFailed
		}
	}
	
	func sign() async throws {
		guard let cert = _certificate else {
			throw SigningFileHandlerError.missingCertifcate
		}

		StdoutCapture.shared.start { SigningLog.shared.info($0) }
		defer { StdoutCapture.shared.stop() }

		let credentials = await MainActor.run {
			(Storage.shared.getFile(.provision, from: cert),
			 Storage.shared.getFile(.certificate, from: cert)?.path ?? "", cert.password ?? "")
		}
		let provision = _profile?.url ?? credentials.0
		_ = try SigningBundleFiles.executable(in: _appUrl)
		var targets: [(bundle: URL, profile: Data)] = []
		for (path, profile) in _extensionProfiles {
			let bundle = _appUrl.appendingPathComponent(path)
			try SigningBundleFiles.validate(bundle, in: _appUrl)
			_ = try SigningBundleFiles.executable(in: bundle)
			try SigningBundleFiles.validate(bundle.appendingPathComponent("_CodeSignature/CodeResources"), in: bundle)
			try SigningBundleFiles.validate(bundle.appendingPathComponent("embedded.mobileprovision"), in: bundle)
			let expected = try Data(contentsOf: URL(fileURLWithPath: profile.provision))
			guard !expected.isEmpty else { throw SigningFileHandlerError.signFailed }
			targets.append((bundle, expected))
		}
		var callbackFailed = false
		let succeeded = Zsign.sign(
			appPath: _appUrl.relativePath,
			provisionPath: provision?.path ?? "",
			p12Path: credentials.1,
			p12Password: credentials.2,
			entitlementsPath: _options.appEntitlementsFile?.path ?? "",
			profiles: _extensionProfiles,
			removeProvision: _options.removeProvisioning && provision == credentials.0,
			completion: { success in
				if !success { callbackFailed = true }
			}
		)
		guard succeeded, !callbackFailed else { throw SigningFileHandlerError.signFailed }
		try verifyOutput(in: _appUrl)
		for target in targets {
			try SigningBundleFiles.validate(target.bundle, in: _appUrl)
			try verifyOutput(in: target.bundle)
			let embedded = target.bundle.appendingPathComponent("embedded.mobileprovision")
			try SigningBundleFiles.validate(embedded, in: target.bundle)
			guard try embedded.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
				  try Data(contentsOf: embedded) == target.profile else { throw SigningFileHandlerError.signFailed }
		}
	}
	
	func adhocSign() async throws {
		StdoutCapture.shared.start { SigningLog.shared.info($0) }
		defer { StdoutCapture.shared.stop() }

		_ = try SigningBundleFiles.executable(in: _appUrl)
		var callbackFailed = false
		let succeeded = Zsign.sign(
			appPath: _appUrl.relativePath,
			entitlementsPath: _options.appEntitlementsFile?.path ?? "",
			adhoc: true,
			removeProvision: _options.removeProvisioning,
			completion: { success in
				if !success { callbackFailed = true }
			}
		)
		guard succeeded, !callbackFailed else { throw SigningFileHandlerError.signFailed }
		try verifyOutput(in: _appUrl)
	}

	// SignNode may skip a target on iOS. Unrequested nested apps can be resources.
	private func verifyOutput(in bundle: URL) throws {
		let executable = try SigningBundleFiles.executable(in: bundle)
		guard Zsign.checkSigned(appExecutable: executable.path) else {
			throw SigningValidationError("Missing or unreadable code signature: \(executable.lastPathComponent)")
		}
		let resources = bundle.appendingPathComponent("_CodeSignature/CodeResources")
		try SigningBundleFiles.validate(resources, in: bundle)
		guard (try resources.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
			throw SigningValidationError("Missing code signature resources: \(bundle.lastPathComponent)")
		}
	}
}

struct SigningValidationError: LocalizedError {
	let errorDescription: String?
	init(_ reason: String) { errorDescription = reason }
}

enum SigningBundleFiles {
	static func validate(_ target: URL, in app: URL) throws {
		guard target.path.hasPrefix(app.path + "/"), !target.pathComponents.contains("..") else {
			throw SigningFileHandlerError.appNotFound
		}
		// A dangling link may start resolving once a later tweak places its files.
		var current = app
		for part in target.pathComponents.dropFirst(app.pathComponents.count) {
			current.appendPathComponent(part)
			guard (try? FileManager.default.destinationOfSymbolicLink(atPath: current.path)) == nil else {
				throw SigningFileHandlerError.appNotFound
			}
		}
	}

	// Use the name zsign reads, not Bundle.executableURL's inferred fallback.
	static func executable(in bundle: URL) throws -> URL {
		let bundle = bundle.resolvingSymlinksInPath().standardizedFileURL
		try validate(bundle.appendingPathComponent("Info.plist"), in: bundle)
		if let name = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist"))?["CFBundleExecutable"] as? String,
		   !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) {
			let file = bundle.appendingPathComponent(name).resolvingSymlinksInPath().standardizedFileURL
			if file.path.hasPrefix(bundle.path + "/"),
			   (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
			   FileManager.default.isReadableFile(atPath: file.path) {
				return file
			}
		}
		throw SigningValidationError("Missing or unreadable executable in \(bundle.lastPathComponent)")
	}

}
