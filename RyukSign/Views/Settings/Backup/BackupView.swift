//
//  BackupView.swift
//  RyukSign
//
//  Created by Ryuk
//

import SwiftUI
import NimbleViews

// MARK: - View
struct BackupView: View {
	@State private var _isWorking = false
	@State private var _showRestorePassword = false
	@State private var _password = ""
	@State private var _pendingImport: StagedBackup?
	@State private var _operation: Task<Void, Never>?
	@State private var _archive: BackupArchive?
	@State private var _showExportPicker = false
	@State private var _pendingExport: (components: BackupComponents, password: String)?
	@State private var _pendingRestore: (BackupInspection, Set<BackupItemID>)?

	// MARK: Body
	var body: some View {
		NBList(.localized("Backup & Restore")) {
			Section {
				Button {
					_pendingExport = nil
					_showExportPicker = true
				} label: {
					Label(.localized("Create Backup"), systemImage: "square.and.arrow.up")
				}
				.settingsAnchor(.localized("Create Backup"))
			} footer: {
				Text(.localized("Saves what you pick to one file. Signed and imported apps aren't included."))
			}

			Section {
				Button {
					DocumentPicker.open([.ryukBackup], folder: .backups) { urls in
						guard let url = urls.first else { return }
						do {
							let staged = try StagedBackup(copying: url)
							_pendingImport = staged
							_password = ""
							if BackupCrypto.isEncrypted(staged.url) {
								_showRestorePassword = true
							} else {
								_openBackup()
							}
						} catch {
							Toast.error(error.localizedDescription)
						}
					}
				} label: {
					Label(.localized("Restore from Backup"), systemImage: "square.and.arrow.down")
				}
				.settingsAnchor(.localized("Restore from Backup"))
			} footer: {
				Text(.localized("Open a backup file, then pick what comes back."))
			}
		}
		.disabled(_isWorking)
		.animation(.easeInOut(duration: 0.2), value: _isWorking)
		.overlay { _workingOverlay }
		.sheet(isPresented: $_showExportPicker, onDismiss: _runExport) {
			let available = BackupManager.shared.availableComponents()
			BackupComponentsView(
				title: .localized("Create Backup"),
				confirmTitle: .localized("Create"),
				available: available.components,
				counts: available.counts,
				footer: .localized("Choose what to include in this backup."),
				passwordFooter: .localized("Leave it empty for an unencrypted backup."),
				onConfirm: { _pendingExport = ($0, $1) }
			)
		}
		.sheet(item: $_archive, onDismiss: _runRestore) { archive in
			RestorePreviewView(inspection: archive) { selected in
				_pendingRestore = (archive, selected)
			}
		}
		.alert(.localized("Backup Password"), isPresented: $_showRestorePassword) {
			SecureField(.localized("Password"), text: $_password)
			Button(.localized("Cancel"), role: .cancel) { _pendingImport = nil; _password = "" }
			Button(.localized("Continue")) { _openBackup() }
		} message: {
			Text(.localized("Enter the password this backup was encrypted with."))
		}
		.onDisappear {
			_operation?.cancel()
			_pendingImport = nil
			_password = ""
		}
	}

	@ViewBuilder
	private var _workingOverlay: some View {
		if _isWorking {
			ZStack {
				Color(.systemBackground).opacity(0.6).ignoresSafeArea()
				VStack(spacing: 14) {
					ProgressView()
					Text(.localized("Working…"))
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
				.padding(24)
				.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
			}
			.transition(.opacity)
		}
	}

	private func _runExport() {
		guard let pending = _pendingExport else { return }
		_pendingExport = nil
		_isWorking = true
		_operation = Task {
			do {
				let url = try await BackupManager.shared.makeBackup(
					password: pending.password,
					components: pending.components
				)
				_isWorking = false
				Toast.success(.localized("Backup created"))
				DocumentPicker.export([url]) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
			} catch {
				_isWorking = false
				if !Task.isCancelled { Toast.error(error.localizedDescription) }
			}
		}
	}

	private func _openBackup() {
		guard let staged = _pendingImport else { return }
		_pendingImport = nil
		let password = _password
		_password = ""
		_isWorking = true
		_operation = Task {
			do {
				let archive = try await BackupManager.shared.open(staged, password: password)
				try Task.checkCancellation()
				_isWorking = false
				guard !archive.contents.isEmpty else {
					Toast.error(.localized("This backup is empty."))
					return
				}
				_archive = archive
			} catch {
				_isWorking = false
				if !Task.isCancelled { Toast.error(error.localizedDescription) }
			}
		}
	}

	private func _runRestore() {
		guard let (archive, selected) = _pendingRestore else { return }
		_pendingRestore = nil
		_isWorking = true
		_operation = Task {
			defer { _isWorking = false }
			do {
				let summary = try await BackupManager.shared.restore(archive, selected: selected)
				if !Task.isCancelled { _presentRestoreComplete(summary) }
			} catch {
				if !Task.isCancelled { Toast.error(error.localizedDescription) }
			}
		}
	}

	private func _presentRestoreComplete(_ summary: BackupRestoreSummary) {
		let needsRestart = !summary.restored.intersection([.settings, .certificates]).isEmpty
		let message = needsRestart
			? summary.lines.joined(separator: "\n") + "\n\n" + .localized("RyukSign will restart to apply the backup.")
			: summary.lines.joined(separator: "\n")

		UIAlertController.showAlert(
			title: .localized("Restore Complete"),
			message: message,
			actions: [
				needsRestart
				? UIAlertAction(title: .localized("Restart"), style: .default) { _ in
					UIApplication.shared.suspendAndReopen()
				}
				: UIAlertAction(title: .localized("Done"), style: .default, handler: nil)
			]
		)
	}
}
