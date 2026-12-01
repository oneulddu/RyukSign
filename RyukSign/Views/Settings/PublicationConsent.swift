import SwiftUI
import UserNotifications

@MainActor
final class PublicationConsent: ObservableObject {
	enum Channel: String, CaseIterable {
		case updates = "RyukSign.notifyAppUpdates", news = "RyukSign.notifySourceNews"
		var enabled: Bool { UserDefaults.standard.bool(forKey: rawValue) }
	}
	static let shared = PublicationConsent()
	private struct Request { let id: UUID, task: Task<Bool,Never> }
	private var request: Request?
	private var requestedBy: [Channel:UUID] = [:]
	private var generation: UInt64 = 0
	@Published private(set) var pending = Set<Channel>()
	private var edits: [Channel: UInt64] = [:]
	func allowed(_ status: UNAuthorizationStatus) -> Bool {
		[.authorized, .provisional, .ephemeral].contains(status)
	}
	private func authorization() -> Request {
		if let request { return request }
		let job = Task {
			let center = UNUserNotificationCenter.current()
			let status = await center.notificationSettings().authorizationStatus
			guard !Task.isCancelled else { return false }
			if status != .notDetermined { return allowed(status) }
			return (try? await center.requestAuthorization(options: [.alert, .sound, .badge, .providesAppNotificationSettings])) == true
		}
		let current = Request(id:UUID(),task:job)
		request = current
		return current
	}
	private func result(_ current: Request) async -> Bool {
		let granted = await current.task.value
		if request?.id == current.id { request = nil }
		return granted
	}
	func authorize() async -> Bool { await result(authorization()) }
	func set(_ enabled: Bool, for channel: Channel) {
		edits[channel, default: 0] += 1
		let edit = edits[channel]
		let epoch = generation
		if enabled {
			let current = authorization()
			requestedBy[channel] = current.id
			pending.insert(channel)
			Task {
				let granted = await result(current)
				guard epoch == generation, edit == edits[channel], requestedBy[channel] == current.id else { return }
				requestedBy[channel] = nil
				pending.remove(channel)
				apply(granted, to: channel)
			}
		} else {
			requestedBy[channel] = nil
			pending.remove(channel)
			apply(false, to: channel)
		}
	}
	func reset() {
		generation += 1
		request?.task.cancel(); request = nil
		pending.removeAll(); edits.removeAll(); requestedBy.removeAll()
	}
	private func apply(_ enabled: Bool, to channel: Channel) {
		UserDefaults.standard.set(enabled, forKey: channel.rawValue)
		PublicationController.shared.invalidate(channel: channel)
		PublicationController.shared.schedule()
	}
	func reconcile() async {
		let revisions = edits
		let epoch = generation
		let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
		if epoch == generation, !allowed(status), request == nil {
			for channel in Channel.allCases where channel.enabled && revisions[channel] == edits[channel] { set(false, for: channel) }
		}
	}
}

struct PublicationToggle: View {
	let channel: PublicationConsent.Channel
	@AppStorage private var enabled: Bool
	init(_ channel: PublicationConsent.Channel) {
		self.channel = channel
		_enabled = AppStorage(wrappedValue: false, channel.rawValue)
	}
	@ObservedObject private var consent = PublicationConsent.shared
	var body: some View {
		Toggle(channel == .updates ? "Notify about app updates" : "Notify about source news",
			   isOn: Binding(get: { enabled || consent.pending.contains(channel) }, set: { consent.set($0, for: channel) }))
	}
}
