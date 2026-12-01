import SwiftUI
import NimbleExtensions

struct VerificationWarningView: View {
	let notice: VerificationNotice
	@Environment(\.dismiss) private var dismiss

	var body: some View {
		NavigationStack {
			List {
				Section(notice.field) {
					LabeledContent("Expected", value: notice.expected)
					LabeledContent("Actual", value: notice.actual)
				}
				Text(notice.rejected ? "The archive was not added to your Library." : "Import is allowed, but the app may not run on this device.")
			}
			.textSelection(.enabled)
			.navigationTitle(notice.rejected ? "Import rejected" : "Compatibility warning")
			.toolbar { Button("Done") { dismiss() } }
		}
	}

	@MainActor @discardableResult static func present(_ notice: VerificationNotice) -> Bool {
		guard UIApplication.shared.applicationState == .active, let presenter = UIApplication.topViewController() else { return false }
		presenter.present(UIHostingController(rootView: Self(notice: notice)), animated: true)
		return true
	}
}
