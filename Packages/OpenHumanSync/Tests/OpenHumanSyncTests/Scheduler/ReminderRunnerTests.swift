import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct ReminderRunnerTests {
    private func activeReminders(_ h: EngineHarness) throws -> [ReminderSummary] {
        try h.store.activeReminders(account: h.account, limit: 100)
    }

    /// The inbox moves a reminder makes; the label removal that finishes a reminder is not one.
    private func schedulerInboxOps(_ h: EngineHarness) throws -> [OperationItem] {
        try h.ops().filter { op in
            guard op.origin == .scheduler, case let .modifyLabels(_, add, _, _) = op.payload else { return false }
            return add.contains(GmailLabelID("INBOX"))
        }
    }

    private func syncOnce(_ h: EngineHarness) async throws {
        try await AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock).sync(reason: "test")
    }

    @Test func firesAtTheDueTimeAndNeverBefore() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        let engine = h.engine()
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        await h.gmail.simulateWebArchive(threadID: thread)
        _ = try await engine.syncNow(h.account, reason: "test")
        let due = h.clock.now.addingTimeInterval(3_600)
        _ = try await engine.perform(.setReminder(try h.ref(thread), dueAt: due, condition: .always), origin: .app)
        let scheduler = try #require(await engine.scheduler(for: h.account))
        try await h.waitForSchedulerIdle(engine)

        h.clock.advance(to: due.addingTimeInterval(-1))
        try await eventually("armed for the due time") { await scheduler.nextFire == due }
        #expect(events.remindersFired.isEmpty)
        #expect(try activeReminders(h).count == 1)
        #expect(!(await h.serverLabels(ofThread: thread)).contains("INBOX"))

        h.clock.advance(to: due)
        try await eventually("fired") { events.remindersFired.count == 1 }
        #expect(events.remindersFired.first?.0.gmailThreadID.rawValue == thread)
        #expect(events.remindersFired.first?.1 == .zero)
        #expect(try activeReminders(h).isEmpty)
        try await eventually("back in the inbox on Gmail") { (await h.serverLabels(ofThread: thread)).contains("INBOX") }
        #expect(try h.inbox().first == thread)
        #expect(try h.ops().contains { $0.origin == .scheduler && $0.status == .succeeded })
        await engine.stop()
    }

    @Test func aReminderDueWhileTheAppWasClosedFiresAtLaunchWithOverdueBy() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[1]
        try await syncOnce(h)
        await h.gmail.simulateWebArchive(threadID: thread)
        try await syncOnce(h)
        let due = h.clock.now.addingTimeInterval(600)
        _ = try h.store.apply(.setReminder(try h.ref(thread), dueAt: due, condition: .always), origin: .app)
        h.clock.advance(by: .seconds(7_200))
        let engine = h.engine()
        let events = EngineEvents(engine)
        await engine.start()
        try await eventually("fired at launch") { events.remindersFired.count == 1 }
        #expect(events.remindersFired.first?.1 == .seconds(6_600))
        try await eventually("back in the inbox on Gmail") { (await h.serverLabels(ofThread: thread)).contains("INBOX") }
        await engine.stop()
    }

    @Test func aReplyThatArrivedWhileClosedSatisfiesAnIfNoReplyReminder() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        try await syncOnce(h)
        await h.gmail.simulateWebArchive(threadID: thread)
        try await syncOnce(h)
        let due = h.clock.now.addingTimeInterval(600)
        _ = try h.store.apply(.setReminder(try h.ref(thread), dueAt: due, condition: .ifNoReply), origin: .app)
        await h.gmail.deliver(from: "Alice Example <alice@example.com>", subject: "Re: Seeded thread 0",
                              body: "Synthetic reply.", labels: ["UNREAD"], threadID: thread)
        h.clock.advance(by: .seconds(7_200))
        let engine = h.engine()
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSchedulerIdle(engine)
        #expect(try activeReminders(h).isEmpty)
        #expect(events.remindersFired.isEmpty)
        #expect(try schedulerInboxOps(h).isEmpty)
        #expect(!(await h.serverLabels(ofThread: thread)).contains("INBOX"))
        await engine.stop()
    }

    @Test func aReplyBeforeTheDueTimeSatisfiesItAtOnce() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[2]
        let engine = h.engine()
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        _ = try await engine.perform(.setReminder(try h.ref(thread), dueAt: h.clock.now.addingTimeInterval(86_400),
                                                  condition: .ifNoReply), origin: .app)
        _ = try await engine.perform(.archive([try h.ref(thread)]), origin: .app)
        #expect(try activeReminders(h).count == 1)
        await h.gmail.deliver(subject: "Re: Seeded thread 2", body: "Synthetic reply.", labels: ["UNREAD"],
                              threadID: thread)
        h.clock.advance(by: .seconds(60))
        try await eventually("satisfied before its due time") { try activeReminders(h).isEmpty }
        #expect(events.remindersFired.isEmpty)
        #expect(try schedulerInboxOps(h).isEmpty)
        await engine.stop()
    }

    @Test func markDoneBeforeTheDueTimeKeepsTheReminder() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        let engine = h.engine()
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        let due = h.clock.now.addingTimeInterval(1_800)
        _ = try await engine.perform(.setReminder(try h.ref(thread), dueAt: due, condition: .always), origin: .app)
        let done = try await engine.perform(.archive([try h.ref(thread)]), origin: .app)
        try await eventually("archived on Gmail") { try h.store.operation(done.operationIDs[0])?.status == .succeeded }
        #expect(try activeReminders(h).count == 1)
        h.clock.advance(to: due)
        try await eventually("fired") { events.remindersFired.count == 1 }
        try await eventually("back in the inbox on Gmail") { (await h.serverLabels(ofThread: thread)).contains("INBOX") }
        await engine.stop()
    }

    @Test func aTrashedThreadCancelsSilentlyAndASnoozedThreadKeepsItsSnooze() async throws {
        let h = try await EngineHarness(threads: 4)
        let trashed = h.threads[0], snoozed = h.threads[1]
        try await syncOnce(h)
        for message in await h.gmail.messageIDs(inThread: trashed) {
            await h.gmail.modifyLabels(messageID: message, add: ["TRASH"], remove: ["INBOX"])
        }
        let stamp = await h.snoozeOnServer(snoozed, until: h.clock.now.addingTimeInterval(30 * 86_400))
        let engine = h.engine()
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        let due = h.clock.now.addingTimeInterval(600)
        _ = try await engine.perform(.setReminder(try h.ref(trashed), dueAt: due, condition: .always), origin: .app)
        _ = try await engine.perform(.setReminder(try h.ref(snoozed), dueAt: due, condition: .always), origin: .app)
        h.clock.advance(to: due)
        try await eventually("both decided") { try activeReminders(h).isEmpty }
        try await eventually("the snoozed thread's reminder fired") { events.remindersFired.count == 1 }
        #expect(events.remindersFired.first?.0.gmailThreadID.rawValue == snoozed)
        #expect(try schedulerInboxOps(h).isEmpty)
        let labels = await h.serverLabels(ofThread: snoozed)
        #expect(!labels.contains("INBOX"))
        #expect(labels.contains(try #require(await h.gmail.labelID(named: stamp))))
        #expect(!(await h.serverLabels(ofThread: trashed)).contains("INBOX"))
        await engine.stop()
    }

    @Test func aReminderFiredLateTagsTheThreadAsReturned() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[1]
        try await syncOnce(h)
        await h.gmail.simulateWebArchive(threadID: thread)
        try await syncOnce(h)
        let due = h.clock.now.addingTimeInterval(600)
        _ = try h.store.apply(.setReminder(try h.ref(thread), dueAt: due, condition: .always), origin: .app)
        #expect(try h.store.thread(try h.ref(thread))?.returnedByReminder == false)
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let context = RunnerContext(account: h.account, store: h.store, syncer: syncer, api: h.gmail, clock: h.clock,
                                    jitter: .zero, emit: { _ in }, pokeDrainer: {}, isReachable: { true },
                                    labelsFreshness: LabelsFreshness())
        try await ReminderRunner(context).reconcile(account: h.account, now: due.addingTimeInterval(3 * 86_400))
        #expect(try activeReminders(h).isEmpty)
        #expect(try h.inbox().first == thread)
        #expect(try h.store.thread(try h.ref(thread))?.returnedByReminder == true)
        #expect(try h.store.thread(try h.ref(h.threads[0]))?.returnedByReminder == false)
    }

    @Test func anAccountWithoutModifyRunsNoReminderScheduler() async throws {
        let h = try await EngineHarness(scopes: [GmailScope.readonly])
        try await syncOnce(h)
        _ = try h.store.apply(.setReminder(try h.ref(h.threads[0]), dueAt: h.clock.now.addingTimeInterval(60),
                                           condition: .always), origin: .app)
        let engine = h.engine()
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        h.clock.advance(by: .seconds(3_600))
        try await h.waitForSyncs(engine, 2)
        #expect(await engine.scheduler(for: h.account) == nil)
        #expect(events.remindersFired.isEmpty)
        #expect(try activeReminders(h).count == 1)
        await engine.stop()
    }
}
