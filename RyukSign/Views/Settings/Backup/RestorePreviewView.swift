import SwiftUI
import NimbleViews

struct RestorePreviewView: View {
	@Environment(\.dismiss) private var dismiss
	let inspection: BackupInspection
	let onConfirm: (Set<BackupItemID>) -> Void
	@State private var selection: Set<BackupItemID>

	init(inspection: BackupInspection, onConfirm: @escaping (Set<BackupItemID>) -> Void) {
		self.inspection = inspection
		self.onConfirm = onConfirm
		_selection = State(initialValue: Set(inspection.items.map(\.id)))
	}

	var body: some View {
		NBNavigationView(.localized("Restore Preview"), displayMode: .inline) {
			Form {
				Section {
					Text(verbatim: .localized("Created %@ · RyukSign %@", arguments:
						inspection.manifest.createdAt.formatted(date: .abbreviated, time: .shortened),
						inspection.manifest.appVersion))
					Text(.localized("Only selected items will be restored. Selected settings replace their current values."))
						.font(.footnote)
				}
				ForEach(BackupComponents.ordered.filter { inspection.contents.contains($0) }, id: \.rawValue) { component in
					let rows = inspection.items.filter { $0.id.key.component == component }
					let ids = Set(rows.map(\.id))
					Section {
						Toggle(isOn: binding(ids)) {
							Label("\(component.title) (\(selection.intersection(ids).count)/\(ids.count))", systemImage: component.icon)
						}
						if component == .settings {
							ForEach(BackupManager.SettingGroup.allCases, id: \.self) { group in
								let settings = rows.filter { $0.settingGroup == group }
								if !settings.isEmpty {
									DisclosureGroup {
										itemRows(settings)
									} label: {
										Toggle(group.title, isOn: binding(Set(settings.map(\.id))))
									}
								}
							}
						} else {
							itemRows(rows)
						}
					} footer: {
						if component == .certificates && inspection.manifest.version >= 3 {
							Text(.localized("Certificate references apply only to certificates already installed. Private keys are not backed up."))
						}
					}
				}
			}
			.toolbar {
				NBToolbarButton(role: .cancel)
				NBToolbarButton(.localized("Restore"), style: .text, placement: .confirmationAction, isDisabled: selection.isEmpty) {
					onConfirm(selection)
					dismiss()
				}
			}
		}
	}

	private func itemRows(_ rows: [BackupInspection.Item]) -> some View {
		ForEach(rows) { row in
			Toggle(isOn: binding([row.id])) { Text(verbatim: row.title) }
		}
	}

	private func binding(_ ids: Set<BackupItemID>) -> Binding<Bool> {
		Binding(get: { ids.isSubset(of: selection) }, set: { enabled in
			if enabled { selection.formUnion(ids) } else { selection.subtract(ids) }
		})
	}
}
