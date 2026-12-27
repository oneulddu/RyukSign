//
//  AutoSignManager.swift
//  RyukSign
//
//  Created by Ryuk on 24.08.2026.
//

import Foundation
import SwiftUI

@MainActor
final class AutoSignManager {
	static let shared = AutoSignManager()

	static let enabledKey = "Feather.autoSignAfterImport"

	private var _tail: Task<Void, Never> = Task {}

	private init() {}

	nonisolated static var isEnabled: Bool {
		UserDefaults.standard.bool(forKey: enabledKey)
	}

	/// True when the saved options can produce a signed app without asking anything.
	nonisolated static var canSign: Bool {
		OptionsManager.shared.options.signingOption != .default || _certificate() != nil
	}

	/// One app at a time. Signing is memory heavy and `SigningLog` is a single shared console.
	func sign(_ app: AppInfoPresentable, installs: Bool, deletesOriginal: Bool = true, skipsEscapeScan: Bool = false) async -> Result<Signed, Error> {
		let job = enqueue(app, installs: installs, deletesOriginal: deletesOriginal, skipsEscapeScan: skipsEscapeScan, isCancelled: { false })
		return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
	}

	func enqueue(_ app: AppInfoPresentable, installs: Bool, deletesOriginal: Bool = true, skipsEscapeScan: Bool = false, isCancelled: @escaping @MainActor () -> Bool) -> Task<Result<Signed, Error>, Never> {
		let previous = _tail
		let job = Task { () -> Result<Signed, Error> in
			await previous.value
			guard !Task.isCancelled, !isCancelled() else { return .failure(CancellationError()) }
			return await Self._perform(app, installs: installs, deletesOriginal: deletesOriginal, skipsEscapeScan: skipsEscapeScan, isCancelled: isCancelled)
		}

		_tail = Task { _ = await job.value }
		return job
	}

	private static func _perform(_ app: AppInfoPresentable, installs: Bool, deletesOriginal: Bool, skipsEscapeScan: Bool, isCancelled: @escaping @MainActor () -> Bool) async -> Result<Signed, Error> {
		var options = Options.batchBase.resolved(for: app)
		if skipsEscapeScan { options.escapeScan = false }
		let certificate = options.signingOption == .default ? _certificate() : nil

		return await FR.signPackageFile(app, using: options, icon: nil, certificate: certificate,
										replacesScratchInput: deletesOriginal, escapeReview: .hold, isCancelled: isCancelled) { signed in
			// The unsigned copy only existed to feed the signer.
			if deletesOriginal { Storage.shared.deleteApp(for: app) }
			if installs {
				InstallQueue.shared.enqueue(signed)
			}
		}
	}

	nonisolated private static func _certificate() -> CertificatePair? {
		Storage.shared.selectedCertificate()
	}
}

extension AutoSignManager {
	enum Action: String, CaseIterable, Codable {
		case keep, sign, install

		static var current: Self {
			guard isEnabled else { return .keep }
			return OptionsManager.shared.options.post_installAppAfterSigned ? .install : .sign
		}

		var title: String {
			switch self {
			case .keep: .localized("Add to Library")
			case .sign: .localized("Sign")
			case .install: .localized("Sign & Install")
			}
		}

		var systemImage: String {
			switch self {
			case .keep: "square.and.arrow.down"
			case .sign: "signature"
			case .install: "square.and.arrow.down.on.square"
			}
		}
	}
}
