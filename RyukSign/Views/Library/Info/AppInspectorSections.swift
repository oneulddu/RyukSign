import SwiftUI
import NimbleViews

struct AppInspectorSections: View {
	let app: AppInfoPresentable
	@State private var _inspection: AppInspection?
	@State private var _missing = false
	private let colors: [Color] = [.accentColor, .orange, .purple, .green, .pink, .teal, .gray]

	var body: some View {
		NBSection(.localized("Size")) {
			if let inspection = _inspection {
				Text(bytes(inspection.totalBytes)).font(.title2.weight(.semibold))
				GeometryReader { proxy in
					HStack(spacing: 0) {
						ForEach(Array(inspection.sizeBreakdown.enumerated()), id: \.element.id) { index, slice in
							color(at: index).frame(width: proxy.size.width * CGFloat(slice.bytes) / CGFloat(inspection.totalBytes))
						}
					}
					.clipShape(Capsule())
				}
				.frame(height: 10)
				.accessibilityHidden(true)
				ForEach(Array(inspection.sizeBreakdown.enumerated()), id: \.element.id) { index, slice in
					LabeledContent {
						Text(bytes(slice.bytes))
					} label: {
						Label {
							Text(slice.label)
						} icon: {
							Circle()
								.fill(color(at: index))
								.frame(width: 10, height: 10)
								.accessibilityHidden(true)
						}
					}
				}
			} else if _missing {
				Text(.localized("App bundle unavailable")).foregroundStyle(.secondary)
			} else {
				ProgressView()
			}
		} footer: {
			if let watch = _inspection?.watchApp {
				Text(String.localized("Includes an Apple Watch app (%@). Turn on Remove Apple Watch App in the signing options to strip it and save space.", arguments: bytes(watch.bytes)))
			}
		}
		.task(id: app.uuid) {
			_inspection = nil
			guard let bundle = Storage.shared.getAppDirectory(for: app) else {
				_missing = true
				return
			}
			_missing = false
			let result = await Task.detached(priority: .userInitiated) { AppInspector.inspect(bundle) }.value
			guard !Task.isCancelled else { return }
			_inspection = result
		}
		if let inspection = _inspection {
			NBSection(.localized("Compatibility")) {
				if !inspection.devices.isEmpty { LabeledContent(.localized("Made For"), value: joined(inspection.devices)) }
				if !inspection.architectures.isEmpty { LabeledContent(.localized("Architectures"), value: joined(inspection.architectures)) }
				if let sdk = inspection.builtWithSDK { LabeledContent(.localized("Built For"), value: sdk) }
				if let xcode = inspection.builtWithXcode { LabeledContent(.localized("Built With"), value: xcode) }
				LabeledContent(.localized("App Store Encryption")) {
					switch inspection.encryptionStatus {
					case .encrypted: Label(.localized("Encrypted"), systemImage: "lock.fill").foregroundStyle(.red)
					case .clear: Label(.localized("Decrypted"), systemImage: "lock.open").foregroundStyle(.green)
					default: Text(.localized("Unknown")).foregroundStyle(.secondary)
					}
				}
			} footer: {
				if inspection.encryptionStatus == .encrypted {
					Text(.localized("This app is still encrypted by the App Store, so it won't open after re-signing. Use a decrypted IPA instead."))
				}
			}
			NBSection(.localized("Permissions It Can Ask For")) {
				if inspection.permissions.isEmpty {
					Text(.localized("This app doesn't ask for any permissions.")).foregroundStyle(.secondary)
				}
				ForEach(inspection.permissions) { permission in
					VStack(alignment: .leading) {
						Text(permission.name)
						if !permission.reason.isEmpty { Text(permission.reason).font(.footnote).foregroundStyle(.secondary) }
					}
				}
			}
			NBSection(.localized("Features")) {
				LabeledContent(.localized("Shows in Files"), value: inspection.supportsFiles ? String.localized("Yes") : .localized("No"))
				if !inspection.backgroundModes.isEmpty { LabeledContent(.localized("Runs in Background For"), value: joined(inspection.backgroundModes)) }
				if !inspection.urlSchemes.isEmpty { LabeledContent(.localized("Link Schemes"), value: joined(inspection.urlSchemes.map { "\($0)://" })) }
				if !inspection.languages.isEmpty { LabeledContent(.localized("Languages"), value: joined(inspection.languages)) }
			}
			parts(inspection.frameworks, title: .localized("Frameworks"))
			parts(inspection.extensions, title: .localized("Extensions"))
		}
	}

	@ViewBuilder private func parts(_ parts: [AppInspection.Part], title: String) -> some View {
		if !parts.isEmpty {
			NBSection(title) {
				ForEach(parts) { part in
					LabeledContent {
						Text(bytes(part.bytes))
					} label: {
						VStack(alignment: .leading) {
							Text(part.name)
							if let detail = part.detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
						}
					}
				}
			}
		}
	}

	/// Chart slices and legend rows share this, so each label keeps its slice's color.
	private func color(at index: Int) -> Color { colors[index % colors.count] }
	private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
	private func joined(_ items: [String]) -> String { ListFormatter.localizedString(byJoining: items) }
}
