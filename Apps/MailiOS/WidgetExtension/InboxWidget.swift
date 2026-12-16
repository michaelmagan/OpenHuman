import SwiftUI
import WidgetKit

struct InboxWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.inbox, provider: SnapshotProvider()) { entry in
            InboxWidgetView(snapshot: entry.snapshot)
        }
        .configurationDisplayName("Inbox")
        .description("Unread mail, by split.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct InboxWidgetView: View {
    let snapshot: WidgetSnapshot?
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if let snapshot {
                if family == .systemSmall { small(snapshot) } else { medium(snapshot) }
            } else {
                EmptyWidgetView(title: "Inbox")
            }
        }
        .widgetBackground()
        .widgetURL(WidgetDeepLink.inbox(account: nil, split: nil).url)
    }

    private func small(_ snapshot: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Inbox", systemImage: "tray")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(WidgetText.count(snapshot.unread))
                .font(.system(size: 44, weight: .semibold, design: .rounded))
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText())
            Text("unread").font(.footnote).foregroundStyle(.secondary)
            if let important = snapshot.important, important > 0 {
                Text("\(WidgetText.count(important)) important").font(.footnote).foregroundStyle(.tint)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func medium(_ snapshot: WidgetSnapshot) -> some View {
        HStack(alignment: .top, spacing: 16) {
            small(snapshot).frame(maxWidth: 110)
            VStack(alignment: .leading, spacing: 6) {
                if snapshot.splits.isEmpty {
                    Text(snapshot.isLocked ? "Locked" : "No splits")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(snapshot.splits.prefix(4)) { split in
                    Link(destination: split.link) {
                        HStack {
                            Text(split.name).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(WidgetText.count(split.unread))
                                .monospacedDigit()
                                .foregroundStyle(split.unread > 0 ? Color.primary : Color.secondary)
                        }
                        .font(.subheadline)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
}

/// What a widget shows before the app has written a snapshot
struct EmptyWidgetView: View {
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text("Open Mail to start").font(.subheadline)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
