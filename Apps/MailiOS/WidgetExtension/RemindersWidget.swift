import SwiftUI
import WidgetKit

struct RemindersWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.reminders, provider: SnapshotProvider()) { entry in
            RemindersWidgetView(snapshot: entry.snapshot)
        }
        .configurationDisplayName("Reminders")
        .description("Reminders and snoozed mail due today.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct RemindersWidgetView: View {
    let snapshot: WidgetSnapshot?
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if let snapshot {
                if family == .systemSmall { small(snapshot) } else { medium(snapshot) }
            } else {
                EmptyWidgetView(title: "Due today")
            }
        }
        .widgetBackground()
        .widgetURL(WidgetDeepLink.reminders.url)
    }

    private func small(_ snapshot: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Due today", systemImage: "bell")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(WidgetText.count(snapshot.reminderCount))
                .font(.system(size: 44, weight: .semibold, design: .rounded))
                .minimumScaleFactor(0.6)
            if let first = snapshot.reminders.first {
                Text(first.subject).font(.footnote).lineLimit(2)
            } else if snapshot.isLocked, snapshot.reminderCount > 0 {
                Text("Locked").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func medium(_ snapshot: WidgetSnapshot) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Label("Due today", systemImage: "bell")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(WidgetText.count(snapshot.reminderCount))
                    .font(.system(size: 44, weight: .semibold, design: .rounded))
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: 110, maxHeight: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                if snapshot.reminders.isEmpty {
                    Text(snapshot.isLocked && snapshot.reminderCount > 0 ? "Locked" : "Nothing due")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(snapshot.reminders.prefix(4)) { item in
                    Link(destination: item.link) {
                        HStack(spacing: 6) {
                            Image(systemName: item.isSnooze ? "clock" : "bell").font(.caption).foregroundStyle(.tint)
                            Text(item.subject).font(.subheadline).lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
}
