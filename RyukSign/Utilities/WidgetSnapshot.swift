//
//  WidgetSnapshot.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation

struct WidgetSnapshot: Codable, Equatable {
	struct Certificate: Codable, Equatable {
		var name: String
		var expiration: Date
		var isRevoked: Bool

		func daysLeft(at date: Date) -> Int {
			max(0, Calendar.current.dateComponents([.day], from: date, to: expiration).day ?? 0)
		}
	}

	struct Download: Codable, Equatable, Identifiable {
		enum State: String, Codable {
			case running, paused, processing, finished, failed
		}

		var id: String
		var name: String
		var icon: Data?
		var state: State
		var start: Date?
		var end: Date?

		var isActive: Bool { state != .finished && state != .failed }
	}

	struct VPN: Codable, Equatable {
		var interface: String
		/// iOS has to ask for permission in the app before a widget can turn it on
		var isReady: Bool
	}

	var certificate: Certificate?
	var downloads: [Download] = []
	var vpn: VPN?

	private static var file: URL? {
		FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.ryuk2.anoxclan.com")?
			.appendingPathComponent("widget.json")
	}

	static func load() -> WidgetSnapshot? {
		guard let file, let data = try? Data(contentsOf: file) else { return nil }
		return try? JSONDecoder().decode(Self.self, from: data)
	}

	func save() {
		guard let file = Self.file, let data = try? JSONEncoder().encode(self) else { return }
		try? data.write(to: file, options: .atomic)
	}
}
