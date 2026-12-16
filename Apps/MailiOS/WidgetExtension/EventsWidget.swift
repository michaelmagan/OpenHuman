import SwiftUI
import WidgetKit

struct EventsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.events, provider: SnapshotProvider()) { entry in
            EventsWidgetView(entry: entry)
        }
        .configurationDisplayName("Upcoming")
        .description("Your next events.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline])
    }
}

struct EventsWidgetView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    private var upcoming: [WidgetSnapshot.Event] {
        (entry.snapshot?.events ?? []).filter { $0.end > entry.date }
    }

    var body: some View {
        content
            .widgetBackground()
            .widgetURL(WidgetDeepLink.calendar.url)
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryInline: inline
        case .accessoryRectangular: rectangular
        case .systemMedium: medium
        default: small
        }
    }

    private var locked: Bool { entry.snapshot?.isLocked == true }

    private var countText: String {
        let count = entry.snapshot?.eventCount ?? 0
        return count == 0 ? "No events" : count == 1 ? "1 event today" : "\(count) events today"
    }

    @ViewBuilder private var inline: some View {
        if let next = upcoming.first, !locked {
            Text("\(WidgetText.time(next)) \(next.title)")
        } else {
            Text(entry.snapshot == nil ? "Open Mail" : countText)
        }
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let next = upcoming.first, !locked {
                Text(next.title).font(.headline).lineLimit(2)
                Text(WidgetText.time(next)).font(.caption)
            } else {
                Text("Calendar").font(.headline)
                Text(entry.snapshot == nil ? "Open Mail" : locked ? "\(countText). Locked" : countText).font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Next", systemImage: "calendar")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if entry.snapshot == nil {
                Text("Open Mail to start").font(.subheadline)
            } else if let next = upcoming.first, !locked {
                Text(WidgetText.time(next)).font(.title3.weight(.semibold)).foregroundStyle(.tint)
                Text(next.title).font(.subheadline).lineLimit(3)
            } else {
                Text(countText).font(.subheadline)
                if locked { Text("Locked").font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var medium: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Upcoming", systemImage: "calendar")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            if entry.snapshot == nil {
                Text("Open Mail to start").font(.subheadline)
            } else if locked || upcoming.isEmpty {
                Text(countText).font(.subheadline)
                if locked { Text("Locked").font(.footnote).foregroundStyle(.secondary) }
            } else {
                ForEach(upcoming.prefix(3)) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(WidgetText.time(event)).font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
                            .frame(width: 64, alignment: .leading)
                        Text(event.title).font(.subheadline).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
