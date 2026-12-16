import Foundation
import MailFeatures
import MailModel
import OpenHumanLinks
import WidgetKit

/// What the app knows, in plain values, before it becomes a snapshot
struct WidgetInputs: Sendable, Equatable {
    struct Split: Sendable, Equatable {
        var id: String?
        var name: String
        var unread: Int
    }

    struct Thread: Sendable, Equatable {
        var id: String
        var sender: String
        var subject: String
        var date: Date
    }

    struct Reminder: Sendable, Equatable {
        var id: String
        var threadID: String
        var subject: String
        var due: Date
        var isSnooze: Bool
    }

    struct Account: Sendable, Equatable {
        var email: String
        var inboxUnread: Int
        var importantUnread: Int?
        var splits: [Split]
        var otherUnread: Int
        var threads: [Thread]
        var reminders: [Reminder]
    }

    var accounts: [Account]
    var events: [WidgetSnapshot.Event]
}

enum WidgetSnapshotBuilder {
    static func build(_ inputs: WidgetInputs, now: Date, locked: Bool = false, calendar: Calendar = .current) -> WidgetSnapshot {
        let endOfToday = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        let unread = inputs.accounts.reduce(0) { $0 + $1.inboxUnread }
        let importantCounts = inputs.accounts.compactMap(\.importantUnread)
        let important = importantCounts.isEmpty ? nil : importantCounts.reduce(0, +)

        let upcoming = inputs.events.filter { $0.end > now }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        let dueReminders = inputs.accounts.flatMap { account in
            account.reminders.filter { $0.due < endOfToday && !isSomeday($0.due) }.map { (account.email, $0) }
        }.sorted { ($0.1.due, $0.1.id) < ($1.1.due, $1.1.id) }

        let snapshot = WidgetSnapshot(
            generatedAt: now, isLocked: locked, unread: unread, important: important,
            splits: splits(inputs.accounts), threads: threads(inputs.accounts),
            eventCount: upcoming.filter { $0.start < endOfToday }.count,
            events: upcoming.prefix(WidgetSnapshot.maxEvents).map(clipped),
            reminderCount: dueReminders.count,
            reminders: dueReminders.prefix(WidgetSnapshot.maxReminders).map { email, item in
                WidgetSnapshot.Reminder(id: item.id, subject: WidgetSnapshot.clipped(item.subject), due: item.due,
                                        isSnooze: item.isSnooze, link: threadURL(account: email, thread: item.threadID))
            })
        return locked ? snapshot.redacted() : snapshot
    }

    private static func isSomeday(_ date: Date) -> Bool { ReminderItem.isSomeday(date) }

    private static func clipped(_ event: WidgetSnapshot.Event) -> WidgetSnapshot.Event {
        var copy = event
        copy.title = WidgetSnapshot.clipped(event.title)
        return copy
    }

    /// The same split name on several accounts is one row with the counts added. The row opens the split itself only
    /// when one account has it.
    private static func splits(_ accounts: [WidgetInputs.Account]) -> [WidgetSnapshot.Split] {
        var order: [String] = []
        var rows: [String: (name: String, unread: Int, owners: [(email: String, id: String?)])] = [:]
        func add(_ name: String, _ unread: Int, _ email: String, _ id: String?) {
            let key = name.lowercased()
            if rows[key] == nil { order.append(key) }
            var row = rows[key] ?? (name, 0, [])
            row.unread += unread
            row.owners.append((email, id))
            rows[key] = row
        }
        for account in accounts {
            for split in account.splits { add(split.name, split.unread, account.email, split.id) }
            if !account.splits.isEmpty { add("Other", account.otherUnread, account.email, nil) }
        }
        return order.prefix(WidgetSnapshot.maxSplits).compactMap { key in
            guard let row = rows[key] else { return nil }
            let single = row.owners.count == 1 ? row.owners[0] : nil
            return WidgetSnapshot.Split(name: WidgetSnapshot.clipped(row.name), unread: row.unread, account: single?.email,
                                        split: single?.id)
        }
    }

    private static func threads(_ accounts: [WidgetInputs.Account]) -> [WidgetSnapshot.Thread] {
        accounts.flatMap { account in account.threads.map { (account.email, $0) } }
            .sorted { ($0.1.date, $0.1.id) > ($1.1.date, $1.1.id) }
            .prefix(WidgetSnapshot.maxThreads)
            .map { email, thread in
                WidgetSnapshot.Thread(id: thread.id, sender: WidgetSnapshot.clipped(thread.sender),
                                      subject: WidgetSnapshot.clipped(thread.subject),
                                      link: threadURL(account: email, thread: thread.id))
            }
    }

    static func threadURL(account: String, thread: String) -> URL {
        MailLinkBuilder.url(for: .thread(account: AccountRef(account), threadID: thread))
    }
}

/// Collects the snapshot's inputs from the mail environment
@MainActor
struct EnvironmentWidgetCollector {
    let environment: AppEnvironment

    func collect(now: Date) async -> WidgetInputs? {
        let data = environment.data
        guard let accounts = await Self.first(data.accounts()) else { return nil }
        var inputs: [WidgetInputs.Account] = []
        for account in accounts {
            let counts = await Self.first(data.counts(account.id))
            let splits = (await Self.first(data.splits(account.id)) ?? []).filter(\.enabled).sorted { $0.position < $1.position }
            let inbox = await Self.first(data.threadWindow(.system(.inbox), account: account.id, limit: 30))?.rows ?? []
            let snoozed = await Self.first(data.threadWindow(.system(.snoozed), account: account.id, limit: 30))?.rows ?? []
            let reminders = await Self.first(data.reminders(account.id)) ?? []
            let snoozeItems = snoozed.compactMap { row in
                row.snoozedUntil.map {
                    WidgetInputs.Reminder(id: "snooze.\(row.id.gmailThreadID.rawValue)", threadID: row.id.gmailThreadID.rawValue,
                                          subject: row.subject, due: $0, isSnooze: true)
                }
            }
            inputs.append(WidgetInputs.Account(
                email: account.email, inboxUnread: counts?.inboxUnread ?? 0, importantUnread: counts?.importantUnread,
                splits: splits.map {
                    WidgetInputs.Split(id: $0.id.rawValue, name: $0.name, unread: counts?.splitUnread[$0.id] ?? $0.unreadThreads)
                },
                otherUnread: counts?.otherUnread ?? 0,
                threads: inbox.filter(\.isUnread).prefix(WidgetSnapshot.maxThreads).map {
                    WidgetInputs.Thread(id: $0.id.gmailThreadID.rawValue, sender: $0.participantsDisplay, subject: $0.subject,
                                        date: $0.sortAt)
                },
                reminders: reminders.map {
                    WidgetInputs.Reminder(id: $0.id, threadID: $0.thread.gmailThreadID.rawValue, subject: $0.subject, due: $0.dueAt,
                                          isSnooze: false)
                } + snoozeItems))
        }
        var events: [WidgetSnapshot.Event] = []
        if let calendar = environment.calendar,
           let found = try? await calendar.events(from: now, to: now.addingTimeInterval(2 * 86_400)) {
            events = found.map {
                WidgetSnapshot.Event(id: $0.id, title: $0.title, start: $0.start, end: $0.end, isAllDay: $0.isAllDay)
            }
        }
        return WidgetInputs(accounts: inputs, events: events)
    }

    private static func first<T: Sendable>(_ stream: AsyncThrowingStream<T, Error>) async -> T? {
        do {
            for try await value in stream { return value }
        } catch {}
        return nil
    }
}

/// Writes the widget snapshot to the App Group and asks WidgetKit to reload. Calls that arrive together become one write,
/// and a snapshot that did not change is neither written nor announced.
@MainActor
final class WidgetPublisher {
    typealias Collect = @MainActor (Date) async -> WidgetInputs?

    private let store: WidgetSnapshotStore?
    private let collect: Collect
    private let isLocked: @MainActor () -> Bool
    private let reload: @MainActor () -> Void
    private let now: @MainActor () -> Date
    private let calendar: Calendar
    private let debounce: Duration
    private(set) var pending: Task<Void, Never>?
    private(set) var writes = 0
    private var last: WidgetSnapshot?

    init(store: WidgetSnapshotStore?, collect: @escaping Collect, isLocked: @escaping @MainActor () -> Bool,
         reload: @escaping @MainActor () -> Void = WidgetPublisher.reloadAll, now: @escaping @MainActor () -> Date = { Date() },
         calendar: Calendar = .current, debounce: Duration = .seconds(2)) {
        self.store = store
        self.collect = collect
        self.isLocked = isLocked
        self.reload = reload
        self.now = now
        self.calendar = calendar
        self.debounce = debounce
    }

    static func live(environment: AppEnvironment) -> WidgetPublisher {
        let collector = EnvironmentWidgetCollector(environment: environment)
        return WidgetPublisher(store: .appGroup(), collect: { await collector.collect(now: $0) },
                               isLocked: { AppLockModel.shared.isEnabled })
    }

    static func reloadAll() {
        for kind in WidgetKind.all { WidgetCenter.shared.reloadTimelines(ofKind: kind) }
    }

    /// Publishes after a short pause; a call during the pause joins it
    func schedule() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: debounce)
            pending = nil
            guard !Task.isCancelled else { return }
            await publishNow()
        }
    }

    func publishNow() async {
        guard let store else { return }
        let date = now()
        guard let inputs = await collect(date) else { return }
        let snapshot = WidgetSnapshotBuilder.build(inputs, now: date, locked: isLocked(), calendar: calendar)
        guard !Self.same(snapshot, last) else { return }
        do {
            try store.write(snapshot)
        } catch {
            return
        }
        last = snapshot
        writes += 1
        reload()
    }

    private static func same(_ new: WidgetSnapshot, _ old: WidgetSnapshot?) -> Bool {
        guard var old else { return false }
        old.generatedAt = new.generatedAt
        return old == new
    }
}
