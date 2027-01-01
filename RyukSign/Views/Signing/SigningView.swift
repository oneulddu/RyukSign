//
//  SigningView.swift
//  RyukSign
//
//  Created by samara on 14.04.2025.
//

import SwiftUI
import CoreData
import NimbleViews
import NimbleExtensions

// MARK: - View
struct SigningView: View {
	@Environment(\.dismiss) var dismiss
	@State private var _temporaryOptions: Options = OptionsManager.shared.options
	@State private var _temporaryCertificate: String
	@State private var _isAddingCertificate = false
	@State private var _isSigning = false
	@State private var _preflight: Task<Void, Never>?
	@State private var _compatibilityAlert: CompatibilityAlert?
	@State private var _identityWarning: IdentityWarning?
	@State private var _signingStartedAt: Date?

	private struct CompatibilityAlert: Identifiable {
		let id = UUID()
		let issues: [AppCompatibility.Issue]
		let proceed: (() -> Void)?
	}

	private struct IdentityWarning {
		let selfIdentifier: String
		let effectiveIdentifier: String?
		let options: Options
	}
	@State private var _isLogPresenting = false
	@State private var _postSignAction: (() -> Void)? = nil
	@State var appIcon: UIImage?
	@AppStorage("RyukSign.autoShowSigningLogs") private var _autoShowLogs: Bool = false
	@Environment(\.horizontalSizeClass) private var _sizeClass

	// MARK: Fetch
	@FetchRequest(
		entity: CertificatePair.entity(),
		sortDescriptors: CertificatePair.sortDescriptors,
		animation: .snappy
	) private var certificates: FetchedResults<CertificatePair>
	
	private func _selectedCert() -> CertificatePair? {
		certificates.selected(_temporaryCertificate)
	}

	
	var app: AppInfoPresentable
	
	init(app: AppInfoPresentable) {
		self.app = app
		__temporaryCertificate = State(initialValue: UserDefaults.standard.string(forKey: Storage.selectedCertUUIDKey) ?? "")
	}
		
	// MARK: Body
    var body: some View {
		NBNavigationView("", displayMode: .inline) {
			ScrollViewReader { proxy in
				if _sizeClass == .regular {
					HStack(spacing: 0) {
						Form {
							_identity()
							_signBarSpace
						}
						.disabled(_isSigning)
						.overlay { _signBar }
						Form {
							_advanced(proxy)
						}
						.disabled(_isSigning)
					}
				} else {
					Form {
						_identity()
						_advanced(proxy)
						_signBarSpace
					}
					.disabled(_isSigning)
					.overlay { _signBar }
				}
			}
			.animation(.smooth, value: _isSigning)
			.disabled(_preflight != nil)
			.toolbar {
				NBToolbarButton(role: .dismiss)
				ToolbarItem(placement: .principal) {
					Image("RyukGlyph")
						.resizable()
						.scaledToFit()
						.frame(height: 38)
						.foregroundStyle(.primary)
				}
				NBToolbarButton(
					.localized("Reset"),
					style: .text,
					placement: .topBarTrailing
				) {
					// Reset drops PPQ protection and every override, back to the app's own identity.
					_temporaryOptions = OptionsManager.shared.options
					_temporaryOptions.resetPerApp(for: app)
					appIcon = nil
				}
				ToolbarItem(placement: .topBarTrailing) {
					SigningPresetsMenu(options: _temporaryOptions, icon: appIcon) { preset in
						_temporaryOptions = preset.options
						appIcon = preset.icon
					}
				}
			}
			.sheet(isPresented: $_isLogPresenting, onDismiss: {
				_postSignAction?()
				_postSignAction = nil
			}) {
				SigningLogView()
					.presentationDetents([.medium, .large])
					.presentationDragIndicator(.visible)
			}
			.alert(
				Text(.localized("Bundle Identifier Changed")),
				isPresented: Binding(get: { _identityWarning != nil }, set: { if !$0 { _identityWarning = nil } }),
				presenting: _identityWarning
			) { warning in
				Button(String.localized("Keep %@", arguments: warning.selfIdentifier)) {
					var options = warning.options
					options.preserveIdentifier(warning.selfIdentifier)
					_temporaryOptions.preserveIdentifier(warning.selfIdentifier)
					Presentation.afterDismiss { _runPreflight(using: options) }
				}
				Button(.localized("Sign as Separate App")) {
					Presentation.afterDismiss { _runPreflight(using: warning.options) }
				}
				Button(.localized("Cancel"), role: .cancel) {}
			} message: { warning in
				Text(String.localized(
					"%@ will be signed as %@ instead of %@, so it installs as a separate app rather than updating in place.",
					arguments: Bundle.main.name, warning.effectiveIdentifier ?? String.localized("no identifier"), warning.selfIdentifier
				))
			}
		}
		.onAppear { _temporaryOptions = _temporaryOptions.resolved(for: app) }
		.onDisappear {
			_preflight?.cancel()
			_preflight = nil
			UIApplication.shared.endEditing()
		}
		.alert(item: $_compatibilityAlert) { alert in
			let message = Text(alert.issues.map(\.message).joined(separator: "\n\n"))
			if let proceed = alert.proceed {
				return Alert(title: Text(.localized("Before Signing")), message: message,
							 primaryButton: .default(Text(.localized("Continue")), action: proceed),
							 secondaryButton: .cancel(Text(.localized("Cancel"))))
			}
			return Alert(title: Text(.localized("Can't Sign")), message: message, dismissButton: .default(Text(.localized("OK"))))
		}
    }
}

// MARK: - Extension: View
extension SigningView {
	@ViewBuilder
	private func _identity() -> some View {
		SigningCustomizationView(
			app: app,
			options: $_temporaryOptions,
			appIcon: $appIcon,
			identifierSuggestion: Storage.shared.provisionIdentifier(for: _selectedCert(), app: app.identifier)
		)
		_cert()
	}

	private func _advanced(_ proxy: ScrollViewProxy) -> some View {
		SigningAdvancedView(
			app: app,
			options: $_temporaryOptions,
			certificate: _selectedCert(),
			scrollProxy: proxy
		)
	}

	private var _signBarSpace: some View {
		Rectangle()
			.foregroundStyle(.clear)
			.frame(height: 30)
			.listRowBackground(EmptyView())
	}

	private var _signBar: some View {
		VStack(spacing: 0) {
			Spacer()
			NBVariableBlurView()
				.frame(height: UIDevice.current.userInterfaceIdiom == .pad ? 60 : 80)
				.rotationEffect(.degrees(180))
				.overlay {
					Button {
						if _isSigning {
							_isLogPresenting = true
						} else {
							_start()
						}
					} label: {
						NBSheetButton(title: .localized(_isSigning ? "Show Logs" : "Start Signing"), style: .prominent)
							.overlay(alignment: .trailing) {
								if _isSigning, let start = _signingStartedAt {
									SigningProgressBadge(startedAt: start)
										.padding(.trailing, 28)
										.allowsHitTesting(false)
								}
							}
							.padding()
					}
					.buttonStyle(.plain)
					.offset(y: UIDevice.current.userInterfaceIdiom == .pad ? -20 : -40)
				}
		}
		.ignoresSafeArea(edges: .bottom)
	}

	@ViewBuilder
	private func _cert() -> some View {
		NBSection(.localized("Signing")) {
			if let cert = _selectedCert() {
				AppCapabilitiesRows(app: app, certificate: cert, identifier: _temporaryOptions.appIdentifier) {
					NavigationLink {
						CertificatesView(selectedCert: $_temporaryCertificate)
					} label: {
						CertificatesCellView(
							cert: cert
						)
					}
				}
			} else {
				Button {
					_isAddingCertificate = true
				} label: {
					Label(.localized("Add Certificate"), systemImage: "plus.circle")
				}
			}
		}
		.sheet(isPresented: $_isAddingCertificate, onDismiss: {
			if let uuid = certificates.first?.uuid { _temporaryCertificate = uuid }
		}) {
			CertificatesAddView()
				.presentationDetents([.medium])
		}
	}
	
}

// MARK: - Extension: View (import)
extension SigningView {
	private func _start() {
		guard !_isSigning, _preflight == nil, _compatibilityAlert == nil, _identityWarning == nil else { return }
		guard
			_selectedCert() != nil || _temporaryOptions.signingOption != .default
		else {
			UIAlertController.showAlertWithCancel(
				title: .localized("No Certificate"),
				message: .localized("Import a certificate to start signing."),
				actions: [UIAlertAction(title: .localized("Add Certificate"), style: .default) { _ in
					_isAddingCertificate = true
				}]
			)
			return
		}

		let options = _temporaryOptions
		if let warning = _selfIdentityWarning(for: options) {
			_identityWarning = warning
			return
		}
		_runPreflight(using: options)
	}

	private func _selfIdentityWarning(for options: Options) -> IdentityWarning? {
		guard let selfIdentifier = Bundle.main.bundleIdentifier,
			  app.identifier == selfIdentifier || app.originalIdentifier == selfIdentifier else { return nil }
		let effective = options.effectiveIdentifier(for: app)
		guard effective != selfIdentifier else { return nil }
		return IdentityWarning(selfIdentifier: selfIdentifier, effectiveIdentifier: effective, options: options)
	}

	private func _runPreflight(using options: Options) {
		guard !_isSigning, _preflight == nil, _compatibilityAlert == nil else { return }
		let certificate = _selectedCert()
		NBHaptic.tap()
		let icon = appIcon
		_preflight = Task { @MainActor in
			let issues = await AppCompatibility.issues(for: app, certificate: certificate, options: options)
			guard !Task.isCancelled else { return }
			_preflight = nil
			let blocking = issues.filter { $0.isBlocking(for: options.signingOption) }
			let proceed = { _sign(using: options, certificate: certificate, icon: icon) }
			if !blocking.isEmpty {
				_compatibilityAlert = .init(issues: blocking, proceed: nil)
			} else if !issues.isEmpty {
				_compatibilityAlert = .init(issues: issues, proceed: proceed)
			} else {
				proceed()
			}
		}
	}

	private func _sign(using options: Options, certificate: CertificatePair?, icon: UIImage?) {
		guard !_isSigning else { return }
		_signingStartedAt = Date()
		_isSigning = true
		if _autoShowLogs { _isLogPresenting = true }
		let name = options.appName ?? app.name ?? .localized("Unknown")
		JobActivity.shared.begin(.signing, name)

		FR.signPackageFile(
			app,
			using: options,
			icon: icon,
			certificate: certificate
		) { result in
			switch result {
			case .failure(let error):
				JobActivity.shared.finish(.signing, .failed)
				// Keep the sheet open so the user can fix and retry.
				_isSigning = false
				if error is EscapeScanGate.Cancelled {
					Toast.info(error.localizedDescription, systemImage: "checkmark.shield")
				} else {
					DownloadAlert.reportSigning(failed: [name])
					Toast.error(error.localizedDescription, duration: .sticky)
				}
			case .success(let signed):
				_isSigning = false
				JobActivity.shared.finish(.signing, .done)
				DownloadAlert.reportSigning(signed: [name])
				Toast.success(.localized("Signed successfully"), systemImage: "checkmark.seal.fill")

				let finish = {
					if
						options.post_deleteAppAfterSigned,
						!app.isSigned
					{
						Storage.shared.deleteApp(for: app)
					}

					if options.post_installAppAfterSigned {
						InstallQueue.shared.enqueue(signed)
					}

					dismiss()
				}

				// If the user is watching logs, hold the finish until they close the console.
				if _isLogPresenting {
					_postSignAction = finish
				} else {
					finish()
				}
			}
		}
	}
}

// MARK: - Extension: Identifier
private extension Options {
	static let bundleIdentifierKey = "CFBundleIdentifier"

	/// The identifier the signer writes, via the same Info.plist plan it applies.
	func effectiveIdentifier(for app: AppInfoPresentable) -> String? {
		let info = NSMutableDictionary()
		if let identifier = app.identifier { info[Self.bundleIdentifierKey] = identifier }
		InfoPlistPlan.apply(self, to: info)
		return info[Self.bundleIdentifierKey] as? String
	}

	mutating func preserveIdentifier(_ identifier: String) {
		appIdentifier = identifier
		var overrides = infoPlistOverrideDict
		overrides.removeValue(forKey: Self.bundleIdentifierKey)
		infoPlistOverrideDict = overrides
		let removals = (infoPlistRemovals ?? []).filter { $0 != Self.bundleIdentifierKey }
		infoPlistRemovals = removals.isEmpty ? nil : removals
	}
}

// MARK: - Progress
/// Reads the shared signing log only, so live log lines don't re-render the whole form.
private struct SigningProgressBadge: View {
	@ObservedObject private var _log = SigningLog.shared
	let startedAt: Date

	/// Fixed log lines the signer writes in order; any other stage stays indeterminate.
	private static let _milestones: [(key: String, progress: Double)] = [
		("Copied app bundle", 0.15),
		("Applying modifications", 0.3),
		("Injecting tweaks", 0.5),
		("Signing with %@", 0.7),
		("Modifying without signing", 0.7)
	]

	private var _progress: Double? {
		var reached: Double?
		// Newest first; anything older belongs to a previous run.
		for entry in _log.lines {
			guard let date = entry.date, !(date < startedAt) else { break }
			if let milestone = Self._milestones.first(where: { Self._matches(entry.message, format: .localized($0.key)) }) {
				reached = max(reached ?? 0, milestone.progress)
			}
		}
		return reached
	}

	private static func _matches(_ message: String, format: String) -> Bool {
		guard let placeholder = format.range(of: "%@") else { return message == format }
		let prefix = format[..<placeholder.lowerBound]
		let suffix = format[placeholder.upperBound...]
		return message.count > prefix.count + suffix.count && message.hasPrefix(prefix) && message.hasSuffix(suffix)
	}

	var body: some View {
		if let progress = _progress {
			let percent = progress.formatted(.percent.precision(.fractionLength(0)))
			HStack(spacing: 6) {
				ZStack {
					Circle()
						.stroke(Color.white.opacity(0.3), lineWidth: 2.5)
					Circle()
						.trim(from: 0, to: progress)
						.stroke(Color.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
						.rotationEffect(.degrees(-90))
				}
				.frame(width: 16, height: 16)
				Text(percent)
					.font(.footnote.weight(.semibold).monospacedDigit())
					.foregroundStyle(.white)
			}
			.animation(.smooth, value: progress)
			.accessibilityElement(children: .ignore)
			.accessibilityLabel(Text(.localized("Signing Progress")))
			.accessibilityValue(Text(percent))
		} else {
			ProgressView()
				.progressViewStyle(.circular)
				.tint(.white)
				.accessibilityLabel(Text(.localized("Signing")))
		}
	}
}
