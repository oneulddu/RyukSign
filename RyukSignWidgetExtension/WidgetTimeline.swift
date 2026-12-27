//
//  WidgetTimeline.swift
//  RyukSignWidgetExtension
//
//  Created by Ryuk
//

import SwiftUI
import WidgetKit

struct SnapshotEntry: TimelineEntry {
	let date: Date
	let snapshot: WidgetSnapshot
	let isVPNOn: Bool
}

struct SnapshotProvider: TimelineProvider {
	private static let _vpnCheck: TimeInterval = 300

	private static var _sample: SnapshotEntry {
		SnapshotEntry(
			date: .now,
			snapshot: WidgetSnapshot(
				certificate: .init(name: "RyukSign", expiration: .now + 278 * 86400, isRevoked: false),
				downloads: [
					.init(id: "1", name: "Orbiter", state: .running, start: .now - 40, end: .now + 60),
					.init(id: "2", name: "Spotify", state: .finished)
				],
				vpn: .init(interface: "", isReady: true)
			),
			isVPNOn: true
		)
	}

	static func isVPNOn(_ snapshot: WidgetSnapshot?) -> Bool {
		let interface = snapshot?.vpn.flatMap { NetworkInterfaces.active()[$0.interface] }
		return interface.map(NetworkInterfaces.isTunnel) ?? false
	}

	private static func _entry(at date: Date = .now, _ snapshot: WidgetSnapshot?) -> SnapshotEntry {
		SnapshotEntry(date: date, snapshot: snapshot ?? WidgetSnapshot(), isVPNOn: isVPNOn(snapshot))
	}

	func placeholder(in context: Context) -> SnapshotEntry { Self._sample }

	func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
		let snapshot = WidgetSnapshot.load()
		completion(snapshot == nil && context.isPreview ? Self._sample : Self._entry(snapshot))
	}

	func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
		let snapshot = WidgetSnapshot.load()
		let midnight = Calendar.current.startOfDay(for: .now)
		let dates = [Date.now] + (1...7).compactMap { Calendar.current.date(byAdding: .day, value: $0, to: midnight) }
		let entries = dates.map { Self._entry(at: $0, snapshot) }
		// The VPN can also stop on its own while it's idle
		completion(Timeline(entries: entries, policy: entries[0].isVPNOn ? .after(.now + Self._vpnCheck) : .atEnd))
	}
}

enum WidgetLink {
	static let certificates = URL(string: "ryuksign://certificates")!
	static let updates = URL(string: "ryuksign://updates")!
	static let downloads = URL(string: "ryuksign://downloads")!
	static let vpn = URL(string: "ryuksign://vpn")!
}

struct WidgetAppIcon: View {
	let name: String
	let data: Data?
	let size: CGFloat

	var body: some View {
		let shape = RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
		Group {
			if let image = data.flatMap(UIImage.init) {
				Image(uiImage: image).resizable()
			} else {
				Color.secondary.opacity(0.3)
					.overlay { Text(name.prefix(1)).font(.system(size: size * 0.5, weight: .bold, design: .rounded)) }
			}
		}
		.frame(width: size, height: size)
		.clipShape(shape)
		.overlay { shape.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5) }
	}
}

extension View {
	@ViewBuilder
	func widgetSurface() -> some View {
		if #available(iOS 17.0, *) {
			containerBackground(for: .widget) { Color(.systemBackground) }
		} else {
			modifier(_LegacyMargins())
		}
	}

	func widgetTile() -> some View {
		padding(.horizontal, 12)
			.frame(maxWidth: .infinity, maxHeight: .infinity)
			.background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
	}
}

/// iOS 16 leaves margins to the widget, Lock Screen ones have no room for any
private struct _LegacyMargins: ViewModifier {
	@Environment(\.widgetFamily) private var _family

	func body(content: Content) -> some View {
		switch _family {
		case .accessoryCircular, .accessoryRectangular, .accessoryInline: content
		default: content.padding()
		}
	}
}
