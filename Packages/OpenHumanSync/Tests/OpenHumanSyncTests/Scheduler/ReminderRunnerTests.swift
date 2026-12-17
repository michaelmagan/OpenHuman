import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

/// Reminders that older builds kept only on this Mac: they still fire here until they move to Gmail labels.
@Suite struct ReminderRunnerTests {
    private func activeReminders(_ h: EngineHarness) throws -> [ReminderSummary] {
        try h.store.activeReminders(account: h.account, limit: 100)
    }

    private func syncOnce(_ h: EngineHarness) async throws {
        try await AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock).sync(reason: "test")
    }

    private func context(_ h: EngineHarness, events: EventLog = EventLog(), reachable: Bool = true) -> RunnerContext {
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        return RunnerContext(account: h.account, store: h.store, syncer: syncer, api: h.gmail, clock: h.clock,
                             jitter: .zero, emit: { events.append($0) }, pokeDrainer: {}, isReachable: { reachable },
                             labelsFreshness: LabelsFreshness())
    }

    private func drain(_ h: EngineHarness) async {
        let drainer = OperationDrainer(account: h.account, store: h.store, api: h.gmail, clock: h.clock,
                                       storeClock: h.clock, ownerID: "test-owner", emit: { _ in }, onApplied: { _ in })
        await drainer.drainOnce()
    }

    private func archived(_ h: EngineHarness, _ thread: String) async throws {
        try await syncOnce(h)
        await h.gmail.simulateWebArchive(threadID: thread)
        try await syncOnce(h)
    }

    private func fired(_ events: EventLog) -> [(ThreadRef, Duration)] {
        events.all.compactMap { if case let .reminderFired(ref, overdue) = $0 { return (ref, overdue) } else { return nil } }
    }

    @Test func aLocalReminderFiresAtItsTimeAndNeverBefore() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        try await archived(h, thread)
        let due = h.clock.now.addingTimeInterval(600)
        try h.store.setLocalReminderForTesting(try h.ref(thread), dueAt: due, condition: .always)
        let events = EventLog()
        let runner = ReminderRunner(context(h, events: events))
        try await runner.reconcile(account: h.account, now: due.addingTimeInterval(-1))
        let early = try activeReminders(h)
        #expect(fired(events).isEmpty && early.count == 1)
        try await runner.reconcile(account: h.account, now: due.addingTimeInterval(6_600))
        #expect(fired(events).map(\.1) == [.seconds(6_600)])
        #expect(try activeReminders(h).isEmpty)
        #expect(try h.inbox().first == thread)
        #expect(try h.store.thread(try h.ref(thread))?.returnedByReminder == true)
        h.clock.advance(to: due.addingTimeInterval(6_601))
        await drain(h)
        #expect((await h.serverLabels(ofThread: thread)).contains("INBOX"))
    }

    @Test func aReplySatisfiesALocalOnlyIfNoReplyReminder() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        try await archived(h, thread)
        let due = h.clock.now.addingTimeInterval(600)
        try h.store.setLocalReminderForTesting(try h.ref(thread), dueAt: due, condition: .ifNoReply)
        await h.gmail.deliver(from: "Alice Example <alice@example.com>", subject: "Re: Seeded thread 0",
                              body: "Synthetic reply.", labels: ["UNREAD"], threadID: thread)
        try await syncOnce(h)
        let events = EventLog()
        try await ReminderRunner(context(h, events: events)).reconcile(account: h.account, now: due.addingTimeInterval(60))
        #expect(try activeReminders(h).isEmpty)
        #expect(fired(events).isEmpty)
        #expect(try h.ops().filter { $0.origin == .scheduler }.isEmpty)
    }

    @Test func aLocalReminderMovesToGmailAndIsRetiredOnlyOnceGmailHasIt() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[1]
        try await archived(h, thread)
        let due = h.clock.now.addingTimeInterval(86_400)
        try h.store.setLocalReminderForTesting(try h.ref(thread), dueAt: due, condition: .always)
        #expect(try !h.store.isReminderMigrationDone(account: h.account))
        let runner = SnoozeRunner(context(h))
        let next = try await runner.nextDue(account: h.account, now: h.clock.now)
        #expect(next == h.clock.now.addingTimeInterval(SnoozeRunner.replyCheckInterval))

        try await runner.reconcile(account: h.account, now: h.clock.now)
        #expect(try activeReminders(h).count == 1, "kept until Gmail shows the label")
        await drain(h)
        let stamp = ScheduleLabel(kind: .reminder, due: due).name
        let stampID = try #require(await h.gmail.labelID(named: stamp))
        #expect((await h.serverLabels(ofThread: thread)).contains(stampID))

        try await syncOnce(h)
        try await runner.reconcile(account: h.account, now: h.clock.now)
        #expect(try activeReminders(h).isEmpty)
        #expect(try h.store.isReminderMigrationDone(account: h.account))
        #expect(try h.store.activeReminderRows(account: h.account).map(\.labelName) == [stamp])
        try await runner.reconcile(account: h.account, now: h.clock.now)
        #expect(try h.ops([.pending]).isEmpty, "a second pass changes nothing")
    }

    @Test func aTrashedThreadEndsItsLocalReminderSilently() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        try await syncOnce(h)
        try h.store.setLocalReminderForTesting(try h.ref(thread), dueAt: h.clock.now.addingTimeInterval(60),
                                               condition: .always)
        for message in await h.gmail.messageIDs(inThread: thread) {
            await h.gmail.modifyLabels(messageID: message, add: ["TRASH"], remove: ["INBOX"])
        }
        try await syncOnce(h)
        let events = EventLog()
        try await ReminderRunner(context(h, events: events)).reconcile(account: h.account,
                                                                       now: h.clock.now.addingTimeInterval(120))
        #expect(try activeReminders(h).isEmpty)
        #expect(fired(events).isEmpty)
        #expect(!(await h.serverLabels(ofThread: thread)).contains("INBOX"))
    }
}
