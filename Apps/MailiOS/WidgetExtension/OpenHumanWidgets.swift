import SwiftUI
import WidgetKit

@main
struct OpenHumanWidgets: WidgetBundle {
    var body: some Widget {
        InboxWidget()
        EventsWidget()
        RemindersWidget()
    }
}

struct SnapshotEntry: TimelineEntry {
    let date: Date
    /// Nil until the app has written one
    let snapshot: WidgetSnapshot?
}

/// Every widget reads the one snapshot the app wrote. The app reloads the timelines when it changes; the refresh
/// here only moves events past their end.
struct SnapshotProvider: TimelineProvider {
    var store: WidgetSnapshotStore? = .appGroup()
    var refresh: TimeInterval = 15 * 60

    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: .sample())
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        let now = Date()
        completion(SnapshotEntry(date: now, snapshot: context.isPreview ? .sample(at: now) : store?.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let now = Date()
        let snapshot = store?.read()
        let nextEnd = snapshot?.events.map(\.end).filter { $0 > now }.min()
        let next = min(now.addingTimeInterval(refresh), nextEnd ?? .distantFuture)
        completion(Timeline(entries: [SnapshotEntry(date: now, snapshot: snapshot)], policy: .after(next)))
    }
}

extension View {
    func widgetBackground() -> some View {
        containerBackground(.fill.tertiary, for: .widget)
    }
}

enum WidgetText {
    static func count(_ value: Int) -> String { value > 999 ? "999+" : String(value) }

    static func time(_ event: WidgetSnapshot.Event) -> String {
        event.isAllDay ? "All day" : event.start.formatted(date: .omitted, time: .shortened)
    }
}
