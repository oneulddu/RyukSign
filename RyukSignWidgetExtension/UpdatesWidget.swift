import SwiftUI
import WidgetKit

private struct UpdatesEntry: TimelineEntry {
	enum Display { case live, unavailable, preview }
	let date: Date
	let display: Display
	var snapshot: UpdatesEnvelope? {
		switch display {
		case .live: UpdatesEnvelope.selected(at: UpdatesEnvelope.file, now: Date())
		case .unavailable: nil
		case .preview: .init(version: 1, lastChecked: date, rows: [.init(name: "Example App", version: "2.0")], count: 1)
		}
	}
}

private struct UpdatesProvider: TimelineProvider {
	func placeholder(in context: Context) -> UpdatesEntry {
		.init(date: Date(), display: .preview)
	}
	func getSnapshot(in context: Context, completion: @escaping (UpdatesEntry) -> Void) {
		let date = Date()
		completion(context.isPreview ? placeholder(in: context) : .init(date: date, display: .live))
	}
	func getTimeline(in context: Context, completion: @escaping (Timeline<UpdatesEntry>) -> Void) {
		let date = Date()
		let snapshot = UpdatesEnvelope.selected(at: UpdatesEnvelope.file, now: date)
		var entries = [UpdatesEntry(date: date, display: snapshot == nil ? .unavailable : .live)]
		if let snapshot { entries.append(.init(date: snapshot.lastChecked.addingTimeInterval(UpdatesEnvelope.validity), display: .unavailable)) }
		completion(.init(entries: entries, policy: snapshot == nil ? .never : .atEnd))
	}
}

private struct UpdatesContent: View {
	@Environment(\.widgetFamily) var family
	let entry: UpdatesEntry
	var body: some View {
		VStack(alignment: .leading, spacing: 6) {
			Label("RyukSign", systemImage: "arrow.down.app").font(.headline)
			if let snapshot = entry.snapshot {
				Text(snapshot.count == 0 ? "No public app updates" : "\(snapshot.count) app updates").font(.subheadline)
				ForEach(Array(snapshot.rows.prefix(family == .systemSmall ? 1 : family == .systemMedium ? 2 : 6).enumerated()), id: \.offset) { _, row in
					HStack {
						if let data = row.png, let icon = UIImage(data: data) { Image(uiImage: icon).resizable().frame(width: 22, height: 22) }
						else { Image(systemName: "app") }
						Text(verbatim: row.name); Spacer(); Text(verbatim: row.version)
					}.font(.caption).lineLimit(1)
				}
				Spacer(minLength: 0)
				Text(snapshot.lastChecked, style: .relative).font(.caption2).foregroundStyle(.secondary)
			} else { Text("Open RyukSign").foregroundStyle(.secondary) }
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.widgetURL(URL(string: "feather://updates"))
	}
}

struct UpdatesWidget: Widget {
	var body: some WidgetConfiguration {
		StaticConfiguration(kind: UpdatesEnvelope.kind, provider: UpdatesProvider()) { entry in
			if #available(iOS 17, *) { UpdatesContent(entry: entry).containerBackground(.background, for: .widget) }
			else { UpdatesContent(entry: entry).padding() }
		}
		.configurationDisplayName("App Updates")
		.description("Updates from your public sources.")
		.supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
	}
}
