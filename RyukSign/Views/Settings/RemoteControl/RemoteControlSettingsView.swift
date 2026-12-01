import SwiftUI

private extension RemoteScope {
	var explanation: String {
		switch self {
		case .read: return .localized("Read library, source, certificate and job metadata.")
		case .sign: return .localized("Read metadata, import apps and sign apps. Cannot install or delete.")
		case .admin: return .localized("Read, import and sign, manage sources, delete apps and install signed apps.")
		}
	}
}

struct RemoteControlSettingsView: View {
	@EnvironmentObject private var coordinator: RemoteControlCoordinator
	@Environment(\.scenePhase) private var scenePhase
	@AppStorage(RemoteReservedPorts.preference) private var port = RemoteReservedPorts.defaultPort
	@State private var draft = ""
	@State private var error: String?

	var body: some View {
		Form {
			Section {
				Toggle("Enable Remote CLI", isOn: Binding(get: { coordinator.port != nil }, set: {
					if $0 { apply(start: true) } else { coordinator.stop() }
				}))
				if let activePort = coordinator.port {
					let address = "http://127.0.0.1:\(activePort)"
					Text(verbatim: address).textSelection(.enabled)
					let command = #"curl -X POST -H 'Content-Type: application/json' -d '{"clientName":"CLI","scope":"read"}' \#(address)/api/v1/pair/request"#
					Text(verbatim: command).font(.caption.monospaced()).textSelection(.enabled)
					Button("Copy pairing command") { UIPasteboard.general.string = command }
				}
			} footer: {
				Text("Listens only on 127.0.0.1 while RyukSign is in the foreground. After leaving the app, enable it again here.")
			}
			Section {
				TextField("Port", text: $draft).keyboardType(.numberPad)
				Button("Apply port") { apply(start: coordinator.port != nil) }
				if let error { Text(verbatim: error).foregroundStyle(.red) }
			}
			RemoteClientsView(auth: coordinator.auth)
		}
		.navigationTitle(Text("Remote CLI"))
		.onAppear { draft = String(port) }
	}

	private func apply(start: Bool) {
		guard let new = Int(draft), (1024...65535).contains(new), new != WebManager.shared.port else {
			error = .localized("Choose a port from 1024 to 65535 other than the Web Manager port.")
			return
		}
		do {
			if start {
				guard scenePhase == .active, UIApplication.shared.applicationState == .active else { return }
				try coordinator.start(port: new, reservedPort: WebManager.shared.port)
			}
			port = new
			error = nil
		} catch { self.error = .localized("Could not open the loopback port. Choose another port.") }
	}
}

private struct RemoteClientsView: View {
	@ObservedObject var auth: RemoteControlAuthStore
	@State private var failed = false

	var body: some View {
		Section {
			ForEach(auth.clients) { client in
				VStack(alignment: .leading, spacing: 4) {
					HStack {
						Text(verbatim: client.clientName)
						Spacer()
						Text(verbatim: client.scope.rawValue).font(.caption.bold())
					}
					LabeledContent("Paired on") { Text(client.createdAt, format: .dateTime) }
					LabeledContent("Last Used") {
						if let date = client.lastUsedAt { Text(date, format: .dateTime) }
						else { Text("Not used yet") }
					}
					Button("Revoke client", role: .destructive) { update { try auth.revoke(client.id) } }
				}
			}
			if !auth.clients.isEmpty {
				Button("Revoke all clients", role: .destructive) { update { try auth.revoke(nil) } }
			}
			if failed { Text("Could not access paired clients in Keychain.").foregroundStyle(.red) }
		} header: { Text("Paired clients") }
		.onAppear { update { try auth.refresh() } }
	}

	private func update(_ action: () throws -> Void) {
		do { try action(); failed = false } catch { failed = true }
	}
}

// Root sheets cannot present over another sheet or the install queue's window.
struct RemotePairingPresentation: ViewModifier {
	@ObservedObject var coordinator: RemoteControlCoordinator
	@State private var window: UIWindow?

	func body(content: Content) -> some View {
		content
			.onReceive(coordinator.$prompt.removeDuplicates()) { request in
				window?.isHidden = true
				window = nil
				guard let request, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
					.first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }) else { return }
				let window = UIWindow(windowScene: scene)
				window.windowLevel = .alert + 1
				window.rootViewController = UIHostingController(rootView: RemotePairingView(prompt: request, coordinator: coordinator))
				self.window = window
				window.isHidden = false
			}
	}
}

private struct RemotePairingView: View {
	let prompt: RemoteControlCoordinator.Prompt
	let coordinator: RemoteControlCoordinator

	var body: some View {
		NavigationStack {
			Form {
				Section {
					LabeledContent("Pairing client") { Text(verbatim: prompt.clientName) }
					LabeledContent("Requested scope") { Text(verbatim: prompt.scope.rawValue) }
					Text(verbatim: prompt.scope.explanation)
				}
				Section {
					Text(verbatim: prompt.approvalCode).font(.largeTitle.monospacedDigit())
				} header: { Text("Approval code") } footer: { Text("Approve only if this code matches the one in your CLI.") }
				Button("Approve pairing") { coordinator.decide(prompt, approve: true) }
				Button("Deny pairing", role: .destructive) { coordinator.decide(prompt, approve: false) }
			}
			.navigationTitle(Text("Remote CLI"))
		}
	}
}
