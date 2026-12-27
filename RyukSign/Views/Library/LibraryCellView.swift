//
//  LibraryCellView.swift
//  RyukSign
//
//  Created by samara on 11.04.2025.
//

import SwiftUI
import AltSourceKit
import NimbleExtensions
import NimbleViews

// MARK: - View
struct LibraryCellView: View {
	@Environment(\.horizontalSizeClass) private var horizontalSizeClass
	@Environment(\.editMode) private var editMode
	@State private var _isEncrypted = false
	@State private var _isUpdateChoicePresented = false

	var certInfo: Date.ExpirationInfo? {
		Storage.shared.getCertificate(from: app)?.expiration?.expirationInfo()
	}
	
	var certRevoked: Bool {
		Storage.shared.getCertificate(from: app)?.revoked == true
	}
	
	@ObservedObject private var _offload = AppOffload.shared
	var app: AppInfoPresentable
	@Binding var selectedInfoAppPresenting: AnyApp?
	@Binding var selectedSigningAppPresenting: AnyApp?
	@Binding var selectedAppUUIDs: Set<String>
	var isHighlighted: Bool = false
	var update: AppUpdate?
	/// Updates scope: versions, date, size, notes and both install choices inline.
	var showsUpdateDetails: Bool = false
	var onUpdate: ((AppUpdate) -> Void)?
	var onSelectMore: (() -> Void)?
	
	// MARK: Selections
	private var _isSelected: Bool {
		guard let uuid = app.uuid else { return false }
		return selectedAppUUIDs.contains(uuid)
	}
	
	private func _toggleSelection() {
		guard let uuid = app.uuid else { return }
		NBHaptic.selection()
		if selectedAppUUIDs.contains(uuid) {
			selectedAppUUIDs.remove(uuid)
		} else {
			selectedAppUUIDs.insert(uuid)
		}
	}
	
	// MARK: Body
	var body: some View {
		let isRegular = horizontalSizeClass != .compact
		let isEditing = editMode?.wrappedValue == .active
		
		HStack(spacing: NBSpacing.row) {
			if isEditing {
				Button {
					_toggleSelection()
				} label: {
					Image(systemName: _isSelected ? "checkmark.circle.fill" : "circle")
						.foregroundColor(_isSelected ? .accentColor : .secondary)
						.font(.title2)
				}
				.buttonStyle(.borderless)
			}
			
			_appIcon

			VStack(alignment: .leading, spacing: 4) {
				NBTitleWithSubtitleView(
					title: app.name ?? .localized("Unknown"),
					subtitle: _desc,
					linelimit: 0
				)

				if let update, let onUpdate, !isEditing {
					LibraryUpdateDetails(
						app: app,
						update: update,
						showsDetails: showsUpdateDetails,
						onUpdate: onUpdate,
						onChooseSignedUpdate: { _isUpdateChoicePresented = true }
					)
				}
			}
			.frame(maxWidth: _showsDetails ? .infinity : nil, alignment: .leading)

			if !isEditing, !_showsDetails {
				_buttonActions(for: app)
			}
		}
		.padding(isRegular ? NBSpacing.cellPadding : 0)
		.background(_cellBackground(isRegular: isRegular, isEditing: isEditing))
		.contentShape(Rectangle())
		.onTapGesture {
			if isEditing {
				_toggleSelection()
			}
		}
		.swipeActions(edge: .trailing) {
			if !isEditing {
				Button(.localized("Delete"), systemImage: "trash", role: Confirmation.deleteApps.swipeRole(forOne: true)) {
					Confirmation.delete([app])
				}
				.tint(.red)
			}
		}
		.swipeActions(edge: .leading, allowsFullSwipe: false) {
			if !isEditing {
				_actions(for: app)
			}
		}
		.contextMenu {
			if !isEditing {
				LibraryAppMenu(
					app: app,
					selectedInfoAppPresenting: $selectedInfoAppPresenting,
					selectedSigningAppPresenting: $selectedSigningAppPresenting,
					onUpdate: onUpdate,
					onSelectMore: onSelectMore
				)
			}
		}
		.task(id: app.uuid) {
			guard let bundle = Storage.shared.getAppDirectory(for: app) else {
				_isEncrypted = false
				return
			}
			let status = await Task.detached(priority: .utility) {
				AppInspector.encryption(of: try? SigningBundleFiles.executable(in: bundle))
			}.value
			guard !Task.isCancelled else { return }
			_isEncrypted = status == .encrypted
		}
		.confirmationDialog(
			.localized("Update Available"),
			isPresented: $_isUpdateChoicePresented,
			titleVisibility: .visible,
			presenting: update
		) { update in
			Button(.localized("Download Update")) {
				onUpdate?(update)
			}
			Button(.localized("Install Current Version")) {
				InstallQueue.shared.enqueue(app)
			}
			Button(.localized("Cancel"), role: .cancel) {}
		} message: { update in
			Text(String.localized("Installed %@ • Available %@", arguments: update.installedVersion, update.best.version))
		}
	}

	private var _showsDetails: Bool {
		showsUpdateDetails && update != nil && onUpdate != nil
	}

	/// Encrypted and update badges sit on opposite corners so both stay visible.
	private var _appIcon: some View {
		FRAppIconView(app: app, size: 57)
			.overlay(alignment: .topTrailing) {
				if update != nil {
					_iconBadge("arrow.down.circle.fill", tint: .accentColor)
						.offset(x: 5, y: -5)
						.accessibilityLabel(Text(.localized("Update Available")))
				}
			}
			.overlay(alignment: .topLeading) {
				if _isEncrypted {
					_iconBadge("lock.circle.fill", tint: .orange)
						.offset(x: -5, y: -5)
						.accessibilityLabel(Text(.localized("Encrypted")))
				}
			}
	}

	private func _iconBadge(_ systemName: String, tint: Color) -> some View {
		Image(systemName: systemName)
			.font(.system(size: 18, weight: .semibold))
			.symbolRenderingMode(.palette)
			.foregroundStyle(.white, tint)
			.background(Circle().fill(Color(.systemBackground)).frame(width: 20, height: 20))
	}

	// Single row background so highlight and card share one shape/radius.
	@ViewBuilder
	private func _cellBackground(isRegular: Bool, isEditing: Bool) -> some View {
		let radius = isRegular ? NBRadius.card : NBRadius.medium
		let fill: Color = {
			if isHighlighted { return Color.accentColor.opacity(0.3) }
			if _isSelected && isEditing { return Color.accentColor.opacity(0.1) }
			return isRegular ? Color(.quaternarySystemFill) : .clear
		}()

		RoundedRectangle(cornerRadius: radius, style: .continuous)
			.fill(fill)
			.animation(.easeInOut(duration: 0.3), value: isHighlighted)
	}
	
	private var _desc: String {
		if let version = app.version, let id = app.identifier {
			return "\(version) • \(id)"
		} else {
			return .localized("Unknown")
		}
	}
}

// MARK: - Extension: View
extension LibraryCellView {
	@ViewBuilder
	private func _actions(for app: AppInfoPresentable) -> some View {
		if _offload.contains(app) {
			if _offload.canDownload(app) {
				Button(.localized("Download Again"), systemImage: "arrow.down.circle") { _offload.download(app) }.tint(.blue)
			}
		} else if app.isSigned {
			Button(.localized("Re-sign"), systemImage: "signature") {
				selectedSigningAppPresenting = AnyApp(base: app)
			}
			.tint(.indigo)
		} else {
			Button(.localized("Install"), systemImage: "square.and.arrow.down") {
				InstallQueue.shared.enqueue(app)
			}
			.tint(.blue)
		}

		Button(.localized("Get Info"), systemImage: "info.circle") {
			selectedInfoAppPresenting = AnyApp(base: app)
		}
		.tint(.gray)
	}
	
	@ViewBuilder
	private var _offloadedPill: some View {
		let canDownload = _offload.canDownload(app)
		if app.isSigned || canDownload {
			Button {
				NBHaptic.tap()
				_offload.download(app)
			} label: {
				HStack(spacing: 8) {
					Image(systemName: canDownload ? "icloud.and.arrow.down" : "icloud.slash")
						.font(.subheadline.weight(.semibold))
						.foregroundStyle(.secondary)
						.accessibilityLabel(String.localized("Download Again"))
					FRExpirationPillView(title: .localized("Download"), revoked: certRevoked, expiration: certInfo)
				}
			}
		}
	}

	@ViewBuilder
	private func _buttonActions(for app: AppInfoPresentable) -> some View {
		Group {
			if _offload.contains(app) {
				_offloadedPill
			} else if app.isSigned {
				Button {
					NBHaptic.tap()
					InstallQueue.shared.enqueue(app)
				} label: {
					FRExpirationPillView(
						title: .localized("Install"),
						revoked: certRevoked,
						expiration: certInfo
					)
				}
			} else {
				Button {
					NBHaptic.tap()
					selectedSigningAppPresenting = AnyApp(base: app)
				} label: {
					FRExpirationPillView(
						title: .localized("Sign"),
						revoked: false,
						expiration: nil
					)
				}
			}
		}
		.buttonStyle(.borderless)
	}
}

// MARK: - Update Details
/// Observes downloads on its own so only rows with an update redraw on download progress.
private struct LibraryUpdateDetails: View {
	@ObservedObject private var _downloads = DownloadManager.shared
	@State private var _showsNotes = false

	let app: AppInfoPresentable
	let update: AppUpdate
	let showsDetails: Bool
	let onUpdate: (AppUpdate) -> Void
	let onChooseSignedUpdate: () -> Void

	private var _metadata: String? {
		let listing = update.best.app
		let date = listing.currentDate.map { $0.date.formatted(date: .abbreviated, time: .omitted) }
		let bytes = listing.currentAppVersion?.size.map { Int64(clamping: $0) } ?? listing.size
		let size = bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
		let parts = [date, size].compactMap { $0 }
		return parts.isEmpty ? nil : parts.joined(separator: " • ")
	}

	private var _notes: String? {
		let listing = update.best.app
		let notes = (listing.currentAppVersion?.localizedDescription ?? listing.versionDescription)?
			.trimmingCharacters(in: .whitespacesAndNewlines)
		return notes?.isEmpty == false ? notes : nil
	}

	var body: some View {
		if showsDetails {
			VStack(alignment: .leading, spacing: 6) {
				Text(verbatim: "\(update.installedVersion) → \(update.best.version)")
					.font(.subheadline.weight(.semibold))
					.foregroundStyle(Color.accentColor)
				if let metadata = _metadata {
					Text(verbatim: metadata)
						.font(.caption)
						.foregroundStyle(.secondary)
				}
				if let notes = _notes {
					_releaseNotes(notes)
				}
				if let download = _downloads.download(for: update) {
					_progress(download)
				} else {
					_actions
				}
			}
		} else if let download = _downloads.download(for: update) {
			_progress(download)
		} else {
			Button {
				NBHaptic.tap()
				_choose()
			} label: {
				HStack(spacing: 4) {
					Image(systemName: "arrow.up.circle.fill")
					Text(String.localized("Update to %@", arguments: update.best.version))
				}
				.font(.caption.weight(.semibold))
				.foregroundStyle(Color.accentColor)
				.lineLimit(1)
			}
			.buttonStyle(.borderless)
		}
	}

	private func _choose() {
		if app.isSigned {
			onChooseSignedUpdate()
		} else {
			onUpdate(update)
		}
	}

	private func _releaseNotes(_ notes: String) -> some View {
		VStack(alignment: .leading, spacing: 4) {
			Button {
				withAnimation(.snappy) { _showsNotes.toggle() }
			} label: {
				HStack(spacing: 4) {
					Text(.localized("Release Notes"))
					Image(systemName: "chevron.down")
						.rotationEffect(.degrees(_showsNotes ? 0 : -90))
				}
				.font(.caption.weight(.semibold))
			}
			.buttonStyle(.borderless)
			.accessibilityValue(Text(_showsNotes ? String.localized("Expanded") : String.localized("Collapsed")))

			if _showsNotes {
				Text(notes)
					.font(.caption)
					.foregroundStyle(.secondary)
					.fixedSize(horizontal: false, vertical: true)
			}
		}
	}

	private func _progress(_ download: Download) -> some View {
		HStack(spacing: 8) {
			DownloadProgressButton(download: download)
				.accessibilityElement(children: .ignore)
				.accessibilityLabel(Text(.localized("Cancel Download")))
				.accessibilityAddTraits(.isButton)
				.accessibilityAction {
					if download.canCancel { _downloads.cancelDownload(download) }
				}
			Text(String.localized("Downloading %@", arguments: update.best.version))
				.font(.caption)
				.foregroundStyle(.secondary)
		}
	}

	@ViewBuilder
	private var _actions: some View {
		HStack(spacing: 8) {
			Button {
				NBHaptic.tap()
				onUpdate(update)
			} label: {
				Text(.localized("Download Update")).lineLimit(1)
			}
			.buttonStyle(.borderedProminent)

			if app.isSigned {
				Button {
					NBHaptic.tap()
					InstallQueue.shared.enqueue(app)
				} label: {
					Text(.localized("Install Current Version")).lineLimit(1)
				}
				.buttonStyle(.bordered)
			}
		}
		.font(.caption.weight(.semibold))
		.controlSize(.small)
		.minimumScaleFactor(0.8)
	}
}
