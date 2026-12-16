import Foundation
import MailModel
import Testing
@testable import OpenHumanMail

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("WidgetSnapshotTests-\(UUID().uuidString)", isDirectory: true)
}

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private func event(_ id: String, start: TimeInterval, length: TimeInterval = 1_800, title: String? = nil) -> WidgetSnapshot.Event {
    WidgetSnapshot.Event(id: id, title: title ?? "Event \(id)", start: noon.addingTimeInterval(start),
                         end: noon.addingTimeInterval(start + length), isAllDay: false)
}

private func sampleInputs(events: [WidgetSnapshot.Event] = []) -> WidgetInputs {
    WidgetInputs(accounts: [
        WidgetInputs.Account(
            email: "me@example.test", inboxUnread: 7, importantUnread: 3,
            splits: [WidgetInputs.Split(id: "s1", name: "Team", unread: 4), WidgetInputs.Split(id: "s2", name: "News", unread: 1)],
            otherUnread: 2,
            threads: [WidgetInputs.Thread(id: "t1", sender: "Dana", subject: "Lunch", date: noon.addingTimeInterval(-100)),
                      WidgetInputs.Thread(id: "t2", sender: "Lee", subject: "Budget", date: noon.addingTimeInterval(-50))],
            reminders: [WidgetInputs.Reminder(id: "r1", threadID: "t1", subject: "Reply to Dana", due: noon.addingTimeInterval(600),
                                              isSnooze: false),
                        WidgetInputs.Reminder(id: "r2", threadID: "t9", subject: "Next year", due: ReminderItem.someday, isSnooze: false),
                        WidgetInputs.Reminder(id: "r3", threadID: "t3", subject: "Tomorrow", due: noon.addingTimeInterval(86_400 * 2),
                                              isSnooze: true)])
    ], events: events)
}

@Suite(.timeLimit(.minutes(1)))
struct WidgetSnapshotStoreTests {
    @Test func aSnapshotRoundTripsThroughTheStore() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(directory: root)
        #expect(store.read() == nil)
        let snapshot = WidgetSnapshotBuilder.build(sampleInputs(events: [event("e1", start: 600)]), now: noon, locked: false, calendar: utc)
        try store.write(snapshot)
        #expect(store.read() == snapshot)
        store.remove()
        #expect(store.read() == nil)
    }

    @Test func aSnapshotFromAnotherVersionOrGarbageReadsAsNothing() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(directory: root)
        var snapshot = WidgetSnapshot.sample(at: noon)
        snapshot.version = 99
        try store.write(snapshot)
        #expect(store.read() == nil)
        try Data("not json".utf8).write(to: store.fileURL)
        #expect(store.read() == nil)
    }

    @Test func aLockedSnapshotWithListsStillReadsAsCountsOnly() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(directory: root)
        var snapshot = WidgetSnapshot.sample(at: noon)
        snapshot.isLocked = true
        try store.write(snapshot)
        let read = try #require(store.read())
        #expect(read.threads.isEmpty && read.events.isEmpty && read.reminders.isEmpty)
        #expect(read.unread == snapshot.unread && read.eventCount == snapshot.eventCount)
    }

    @Test func theSnapshotFileNamesNoMessageBody() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(directory: root)
        try store.write(WidgetSnapshotBuilder.build(sampleInputs(), now: noon, locked: false, calendar: utc))
        let text = try String(contentsOf: store.fileURL, encoding: .utf8).lowercased()
        #expect(!text.contains("body") && !text.contains("snippet"))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct WidgetSnapshotBuilderTests {
    @Test func countsSplitsAndTopThreadsAreBuilt() {
        let snapshot = WidgetSnapshotBuilder.build(sampleInputs(), now: noon, locked: false, calendar: utc)
        #expect(snapshot.unread == 7 && snapshot.important == 3 && !snapshot.isLocked)
        #expect(snapshot.splits.map(\.name) == ["Team", "News", "Other"])
        #expect(snapshot.splits.map(\.unread) == [4, 1, 2])
        #expect(snapshot.threads.map(\.subject) == ["Budget", "Lunch"], "newest first")
        #expect(snapshot.threads[0].link.absoluteString == "openhuman://thread/me@example.test/t2")
        #expect(WidgetDeepLink(url: snapshot.splits[0].link) == .inbox(account: "me@example.test", split: "s1"))
    }

    @Test func theSameSplitOnTwoAccountsIsOneRowThatOpensTheInbox() {
        var two = sampleInputs()
        two.accounts.append(WidgetInputs.Account(
            email: "work@example.test", inboxUnread: 1, importantUnread: nil,
            splits: [WidgetInputs.Split(id: "w1", name: "team", unread: 6)], otherUnread: 0, threads: [], reminders: []))
        let snapshot = WidgetSnapshotBuilder.build(two, now: noon, locked: false, calendar: utc)
        #expect(snapshot.unread == 8 && snapshot.important == 3)
        let team = snapshot.splits.first { $0.name == "Team" }
        #expect(team?.unread == 10 && team?.account == nil && team?.split == nil)
    }

    @Test func theAppLockLeavesCountsAndNothingElse() {
        let snapshot = WidgetSnapshotBuilder.build(sampleInputs(events: [event("e1", start: 600, title: "Secret meeting")]), now: noon,
                                                   locked: true, calendar: utc)
        #expect(snapshot.isLocked)
        #expect(snapshot.unread == 7 && snapshot.eventCount == 1 && snapshot.reminderCount == 1)
        #expect(snapshot.threads.isEmpty && snapshot.events.isEmpty && snapshot.reminders.isEmpty)
        let json = (try? JSONEncoder().encode(snapshot)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        for secret in ["Lunch", "Budget", "Dana", "Secret meeting", "Reply to Dana"] { #expect(!json.contains(secret), "\(secret)") }
    }

    @Test func eventsThatEndedAreLeftOutAndTodayIsCounted() {
        let events = [event("past", start: -7_200), event("now", start: -600, length: 1_800), event("soon", start: 3_600),
                      event("tomorrow", start: 86_400 + 100)]
        let snapshot = WidgetSnapshotBuilder.build(sampleInputs(events: events), now: noon, calendar: utc)
        #expect(snapshot.events.map(\.id) == ["now", "soon", "tomorrow"])
        // 1_800_000_000 is 08:00 UTC, so "tomorrow" (24 hours and 100 seconds later) is not today
        #expect(snapshot.eventCount == 2)
    }

    @Test func theListsAreCapped() {
        let many = (0..<20).map { event("e\($0)", start: Double($0) * 100) }
        #expect(WidgetSnapshotBuilder.build(sampleInputs(events: many), now: noon, calendar: utc).events.count == WidgetSnapshot.maxEvents)
    }

    @Test func onlyRemindersAndSnoozesDueTodayAreListed() {
        let snapshot = WidgetSnapshotBuilder.build(sampleInputs(), now: noon, calendar: utc)
        #expect(snapshot.reminders.map(\.id) == ["r1"], "someday and later days are left out")
        #expect(snapshot.reminderCount == 1)
        #expect(snapshot.reminders[0].link.absoluteString == "openhuman://thread/me@example.test/t1")
    }

    @Test func longTextIsClippedToOneLine() {
        var long = sampleInputs()
        long.accounts[0].threads = [WidgetInputs.Thread(id: "t", sender: "A", subject: "Line one\nLine two" + String(repeating: "x", count: 300),
                                                         date: noon)]
        let subject = WidgetSnapshotBuilder.build(long, now: noon, calendar: utc).threads[0].subject
        #expect(!subject.contains("\n") && subject.count <= WidgetSnapshot.maxTextLength + 1)
    }

    @Test func widgetLinksRoundTrip() throws {
        for link in [WidgetDeepLink.inbox(account: nil, split: nil), .inbox(account: "a@example.test", split: "s 1"), .calendar, .reminders] {
            #expect(WidgetDeepLink(url: link.url) == link, "\(link.url)")
        }
        #expect(WidgetDeepLink(url: try #require(URL(string: "openhuman://widget/other"))) == nil)
        #expect(WidgetDeepLink(url: try #require(URL(string: "openhuman://thread/a/b"))) == nil)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct WidgetPublisherTests {
    private final class Probe {
        var inputs: WidgetInputs? = sampleInputs()
        var locked = false
        var reloads = 0
        var time = noon
    }

    private func publisher(_ probe: Probe, store: WidgetSnapshotStore?) -> WidgetPublisher {
        WidgetPublisher(store: store, collect: { _ in probe.inputs }, isLocked: { probe.locked }, reload: { probe.reloads += 1 },
                        now: { probe.time }, calendar: utc)
    }

    @Test func publishingWritesTheSnapshotAndReloadsOnce() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(directory: root)
        let probe = Probe()
        let publisher = publisher(probe, store: store)
        await publisher.publishNow()
        #expect(store.read()?.unread == 7 && probe.reloads == 1 && publisher.writes == 1)
        probe.time = noon.addingTimeInterval(30)
        await publisher.publishNow()
        #expect(probe.reloads == 1 && publisher.writes == 1, "an unchanged snapshot is neither rewritten nor announced")
        probe.inputs?.accounts[0].inboxUnread = 8
        await publisher.publishNow()
        #expect(probe.reloads == 2 && store.read()?.unread == 8)
    }

    @Test func switchingTheLockOnRewritesWithoutSubjects() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(directory: root)
        let probe = Probe()
        let publisher = publisher(probe, store: store)
        await publisher.publishNow()
        #expect(store.read()?.threads.isEmpty == false)
        probe.locked = true
        await publisher.publishNow()
        let locked = try #require(store.read())
        #expect(locked.isLocked && locked.threads.isEmpty && locked.unread == 7 && probe.reloads == 2)
    }

    @Test func nothingIsWrittenWithoutDataOrAStore() async {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WidgetSnapshotStore(directory: root)
        let probe = Probe()
        probe.inputs = nil
        await publisher(probe, store: store).publishNow()
        #expect(store.read() == nil && probe.reloads == 0)
        probe.inputs = sampleInputs()
        await publisher(probe, store: nil).publishNow()
        #expect(probe.reloads == 0)
    }

    @Test func callsMadeTogetherBecomeOnePublish() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = Probe()
        let publisher = WidgetPublisher(store: WidgetSnapshotStore(directory: root), collect: { _ in probe.inputs },
                                        isLocked: { probe.locked }, reload: { probe.reloads += 1 }, now: { probe.time },
                                        calendar: utc, debounce: .zero)
        publisher.schedule()
        publisher.schedule()
        publisher.schedule()
        let task = try #require(publisher.pending)
        await task.value
        #expect(probe.reloads == 1)
    }
}
