import Foundation

/// The small summary the app writes for the widgets. It holds counts and, when the app lock is off, the subject and
/// sender of a few threads, event titles and reminder subjects. It never holds a message body.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct Split: Codable, Equatable, Sendable, Identifiable {
        var name: String
        var unread: Int
        var account: String?
        var split: String?
        var id: String { name }
        var link: URL { WidgetDeepLink.inbox(account: account, split: split).url }
    }

    struct Thread: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var sender: String
        var subject: String
        var link: URL
    }

    struct Event: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var title: String
        var start: Date
        var end: Date
        var isAllDay: Bool
    }

    struct Reminder: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var subject: String
        var due: Date
        var isSnooze: Bool
        var link: URL
    }

    var version = WidgetSnapshot.currentVersion
    var generatedAt: Date
    /// The app lock is on: lists of subjects, titles and senders are empty, and only counts remain.
    var isLocked: Bool
    var unread: Int
    var important: Int?
    var splits: [Split]
    var threads: [Thread]
    /// Events that start or are under way today, from the time the snapshot was written
    var eventCount: Int
    var events: [Event]
    var reminderCount: Int
    var reminders: [Reminder]

    /// The same snapshot with everything but counts removed
    func redacted() -> WidgetSnapshot {
        var copy = self
        copy.isLocked = true
        copy.threads = []
        copy.events = []
        copy.reminders = []
        return copy
    }

    /// Why: a snapshot written just before the lock was switched on must not show its lists afterwards
    var applyingLock: WidgetSnapshot { isLocked ? redacted() : self }

    static func empty(at date: Date, locked: Bool = false) -> WidgetSnapshot {
        WidgetSnapshot(generatedAt: date, isLocked: locked, unread: 0, important: nil, splits: [], threads: [], eventCount: 0,
                       events: [], reminderCount: 0, reminders: [])
    }

    static let maxSplits = 6
    static let maxThreads = 4
    static let maxEvents = 8
    static let maxReminders = 6
    static let maxTextLength = 120

    static func clipped(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > maxTextLength ? String(flat.prefix(maxTextLength)) + "…" : flat
    }

    /// Sample content for the widget gallery and placeholders
    static func sample(at date: Date = Date()) -> WidgetSnapshot {
        let link = WidgetDeepLink.inbox(account: nil, split: nil).url
        return WidgetSnapshot(
            generatedAt: date, isLocked: false, unread: 12, important: 4,
            splits: [Split(name: "Important", unread: 4), Split(name: "Team", unread: 5), Split(name: "News", unread: 3)],
            threads: [Thread(id: "1", sender: "Dana", subject: "Lunch on Friday", link: link)],
            eventCount: 2,
            events: [Event(id: "1", title: "Standup", start: date.addingTimeInterval(1_800), end: date.addingTimeInterval(3_600),
                           isAllDay: false),
                     Event(id: "2", title: "Design review", start: date.addingTimeInterval(7_200),
                           end: date.addingTimeInterval(10_800), isAllDay: false)],
            reminderCount: 1,
            reminders: [Reminder(id: "1", subject: "Send the invoice", due: date.addingTimeInterval(3_600), isSnooze: false,
                                 link: WidgetDeepLink.reminders.url)])
    }
}

/// Reads and writes `widgets/snapshot.json` in the App Group.
struct WidgetSnapshotStore: Sendable {
    static let fileName = "snapshot.json"
    let directory: URL

    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    init(directory: URL) { self.directory = directory }

    static func appGroup(identifier: String = AppGroup.identifier()) -> WidgetSnapshotStore? {
        AppGroup.containerURL(identifier: identifier).map {
            WidgetSnapshotStore(directory: $0.appendingPathComponent("widgets", isDirectory: true))
        }
    }

    func write(_ snapshot: WidgetSnapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: SharedFileProtection.attributes)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(snapshot).write(to: fileURL, options: SharedFileProtection.writeOptions)
    }

    /// The snapshot, with the lock applied. Nil when there is none, it cannot be read, or it is from another version.
    func read() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(WidgetSnapshot.self, from: data),
              snapshot.version == WidgetSnapshot.currentVersion else { return nil }
        return snapshot.applyingLock
    }

    func remove() { try? FileManager.default.removeItem(at: fileURL) }
}

/// Where a tap on a widget goes: `openhuman://widget/<place>`. Thread links are the app's own `openhuman://thread/...`.
enum WidgetDeepLink: Equatable, Sendable {
    case inbox(account: String?, split: String?)
    case calendar
    case reminders

    var url: URL {
        var parts = URLComponents()
        parts.scheme = "openhuman"
        parts.host = "widget"
        switch self {
        case .inbox(let account, let split):
            parts.path = "/inbox"
            let items = [URLQueryItem(name: "account", value: account), URLQueryItem(name: "split", value: split)]
                .filter { $0.value?.isEmpty == false }
            parts.queryItems = items.isEmpty ? nil : items
        case .calendar: parts.path = "/calendar"
        case .reminders: parts.path = "/reminders"
        }
        return parts.url ?? URL(fileURLWithPath: "/")
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == "openhuman", url.host?.lowercased() == "widget" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        switch url.path.lowercased() {
        case "/inbox": self = .inbox(account: value("account"), split: value("split"))
        case "/calendar": self = .calendar
        case "/reminders": self = .reminders
        default: return nil
        }
    }
}

/// The `kind` of each widget, shared by the widget bundle and the app that asks for a reload
enum WidgetKind {
    static let inbox = "dev.openhuman.mail.widget.inbox"
    static let events = "dev.openhuman.mail.widget.events"
    static let reminders = "dev.openhuman.mail.widget.reminders"
    static let all = [inbox, events, reminders]
}
