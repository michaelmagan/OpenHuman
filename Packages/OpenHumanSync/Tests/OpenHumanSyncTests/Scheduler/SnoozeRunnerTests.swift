import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct SnoozeRunnerTests {
    private func snoozeCache(_ h: EngineHarness, _ thread: String) throws -> SnoozeInfo? {
        guard let ref = try h.store.thread(account: h.account, gmailThreadID: GmailThreadID(thread)) else { return nil }
        return try h.store.threadDetail(ref.rowID)?.snooze
    }

    @Test func wakesAtTheMinutePlusJitterAtTheTopOfTheInbox() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        let wake = h.clock.now.addingTimeInterval(600)
        let stamp = await h.snoozeOnServer(thread, until: wake)
        let engine = h.engine()
        await engine.setTestSeams(jitter: .seconds(7))
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("snooze cached") { try snoozeCache(h, thread)?.wakeAt == wake }
        let scheduler = try #require(await engine.scheduler(for: h.account))

        h.clock.advance(to: wake.addingTimeInterval(6))
        try await eventually("armed for wake + jitter") { await scheduler.nextFire == wake.addingTimeInterval(7) }
        #expect(events.snoozesWoken.isEmpty)
        #expect(await h.gmail.callCount(.batchModify) == 0)

        h.clock.advance(to: wake.addingTimeInterval(7))
        try await eventually("woken on Gmail") { (await h.serverLabels(ofThread: thread)).contains("INBOX") }
        let labels = await h.serverLabels(ofThread: thread)
        #expect(labels.contains("UNREAD"))
        #expect(!labels.contains(try #require(await h.gmail.labelID(named: stamp))))
        #expect(!labels.contains(try #require(await h.gmail.labelID(named: OHGmailLabels.snoozed))))
        try await eventually("woke event") { events.snoozesWoken.count == 1 }
        #expect(events.snoozesWoken.first?.1 == .seconds(7))
        #expect(try h.inbox().first == thread)
        try await eventually("cache cleared") { try snoozeCache(h, thread) == nil }
        await engine.stop()
    }

    @Test func twoInstallsDueTogetherWakeOnce() async throws {
        let a = try await EngineHarness()
        let b = try await EngineHarness(threads: 0, clock: a.clock, gmail: a.gmail)
        let thread = a.threads[1]
        let wake = a.clock.now.addingTimeInterval(600)
        _ = await a.snoozeOnServer(thread, until: wake)
        let engineA = a.engine(), engineB = b.engine()
        await engineA.setTestSeams(jitter: .seconds(2))
        await engineB.setTestSeams(jitter: .seconds(9))
        await engineA.start()
        await engineB.start()
        try await a.waitForSyncs(engineA)
        try await b.waitForSyncs(engineB)
        _ = try await engineA.syncNow(a.account, reason: "test")
        _ = try await engineB.syncNow(b.account, reason: "test")
        try await eventually("both cached") {
            try snoozeCache(a, thread)?.wakeAt == wake && snoozeCache(b, thread)?.wakeAt == wake
        }

        a.clock.advance(to: wake.addingTimeInterval(2))
        try await eventually("A woke it") { (await a.serverLabels(ofThread: thread)).contains("INBOX") }
        let schedulerB = try #require(await engineB.scheduler(for: b.account))
        let passes = await schedulerB.passes
        a.clock.advance(to: wake.addingTimeInterval(9))
        try await eventually("B passed and saw the wake") {
            let passed = await schedulerB.passes > passes
            let idle = await schedulerB.nextFire != nil
            return try passed && idle && snoozeCache(b, thread) == nil
        }
        #expect(await a.gmail.callCount(.batchModify) == 1)
        #expect(try b.store.operations(account: b.account, statuses: [], limit: 50).filter { $0.origin == .scheduler }.isEmpty)
        await engineA.stop()
        await engineB.stop()
    }

    @Test func aRescheduleBetweenTheHistoryCheckAndTheActionIsCaughtByTheResourceCheck() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[2]
        let start = h.clock.now
        let wake = start.addingTimeInterval(60)
        _ = await h.snoozeOnServer(thread, until: wake)
        let engine = h.engine()
        await engine.setTestSeams(jitter: .seconds(30))
        await engine.start()
        try await h.waitForSyncs(engine)
        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("cached") { try snoozeCache(h, thread)?.wakeAt == wake }
        h.clock.advance(to: start.addingTimeInterval(60))
        try await h.waitForSyncs(engine, 3)
        let scheduler = try #require(await engine.scheduler(for: h.account))
        try await eventually("armed") { await scheduler.nextFire == wake.addingTimeInterval(30) }

        let later = start.addingTimeInterval(3_600)
        let laterStamp = ScheduleLabel(kind: .snoozed, due: later).name
        let laterID = await h.gmail.addUserLabel(laterStamp)
        let oldID = try #require(await h.gmail.labelID(named: ScheduleLabel(kind: .snoozed, due: wake).name))
        let messages = await h.gmail.messageIDs(inThread: thread)
        await h.gmail.afterNext(.listHistory) { gmail in
            for message in messages { gmail.modifyLabels(messageID: message, add: [laterID], remove: [oldID]) }
        }
        h.clock.advance(to: wake.addingTimeInterval(30))
        try await eventually("rescheduled in the cache") { try snoozeCache(h, thread)?.wakeAt == later }
        #expect(await h.gmail.callCount(.batchModify) == 0)
        #expect(!(await h.serverLabels(ofThread: thread)).contains("INBOX"))
        await engine.stop()
    }

    @Test func aReplyBringsAReminderBackEarlyAndTheReminderStays() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        let stamp = await h.snoozeOnServer(thread, until: h.clock.now.addingTimeInterval(86_400), kind: .reminder)
        let engine = h.engine()
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("cached") { try snoozeCache(h, thread) != nil }
        await h.gmail.deliver(subject: "Re: Seeded thread 0", body: "Synthetic reply.", threadID: thread)
        _ = try await engine.syncNow(h.account, reason: "test")
        let scheduler = try #require(await engine.scheduler(for: h.account))
        let passes = await scheduler.passes
        h.clock.advance(to: h.clock.now.addingTimeInterval(SnoozeRunner.replyCheckInterval + 1))
        try await eventually("checked") { await scheduler.passes > passes }
        try await h.waitForSchedulerIdle(engine, passes: passes + 1)
        #expect((await h.serverLabels(ofThread: thread)).contains(try #require(await h.gmail.labelID(named: stamp))))
        #expect(try h.inbox().contains(thread))
        #expect(events.snoozesWoken.isEmpty)
        #expect(try h.ops().filter { $0.origin == .scheduler }.isEmpty)
        await engine.stop()
    }

    @Test func aReplyEndsAnOnlyIfNoReplyReminderAndNeverAddsTheInbox() async throws {
        for archived in [true, false] {
            let h = try await EngineHarness()
            let thread = h.threads[0]
            let stamp = await h.snoozeOnServer(thread, until: h.clock.now.addingTimeInterval(86_400), kind: .reminder,
                                               condition: .ifNoReply)
            #expect(stamp.hasSuffix("-noreply"))
            let engine = h.engine()
            let events = EngineEvents(engine)
            await engine.start()
            try await h.waitForSyncs(engine)
            _ = try await engine.syncNow(h.account, reason: "test")
            try await eventually("cached") { try snoozeCache(h, thread) != nil }
            // Archived: the reply was read and archived on another device before this one looked
            let replyLabels = archived ? ["UNREAD"] : ["INBOX", "UNREAD"]
            let reply = await h.gmail.deliver(subject: "Re: Seeded thread 0", body: "Synthetic reply.",
                                              labels: replyLabels, threadID: thread)
            _ = try await engine.syncNow(h.account, reason: "test")
            h.clock.advance(to: h.clock.now.addingTimeInterval(SnoozeRunner.replyCheckInterval + 1))
            let stampID = try #require(await h.gmail.labelID(named: stamp))
            try await eventually("reminder labels removed on Gmail (archived: \(archived))") {
                !(await h.serverLabels(ofThread: thread)).contains(stampID)
            }
            let labels = await h.serverLabels(ofThread: thread)
            let replyNow = (await h.gmail.labelIDs(ofMessage: reply.messageID)) ?? []
            #expect(replyNow.contains("INBOX") == !archived, "archived: \(archived)")
            #expect(labels.contains("INBOX") == !archived, "archived: \(archived)")
            let marker = try #require(await h.gmail.labelID(named: OHGmailLabels.reminder))
            #expect(!labels.contains(marker))
            let returned = await h.gmail.labelID(named: OHGmailLabels.reminderReturned)
            #expect(returned == nil, "ended by a reply, not returned")
            #expect(events.snoozesWoken.isEmpty)
            #expect(events.remindersFired.isEmpty)
            await engine.stop()
        }
    }

    @Test func theUsersOwnReplyNotYetSyncedHereIsNotAReply() async throws {
        // mine-sent: Gmail files it as sent; mine-alias: only the sender address says it is the user's; other: a reply
        for variant in ["mine-sent", "mine-alias", "other"] {
            let h = try await EngineHarness()
            let thread = h.threads[0]
            let due = h.clock.now.addingTimeInterval(600)
            let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
            // Why: the first sync lists only the Inbox, so the thread is stored before the reminder takes it out
            try await syncer.sync(reason: "launch")
            _ = await h.snoozeOnServer(thread, until: due, kind: .reminder, condition: .ifNoReply)
            try await syncer.sync(reason: "test")
            #expect(try snoozeCache(h, thread) != nil, "cached (\(variant))")
            let from = variant == "other" ? "Alice Example <alice@example.com>" : "Me <me@example.com>"
            let labels: [String] = switch variant {
            case "mine-sent": ["SENT"]
            case "mine-alias": []
            default: ["UNREAD"]
            }
            // Why: the message lands on Gmail right after this device's preflight sync, so only the live check sees it
            await h.gmail.afterNext(.listHistory) { gmail in
                _ = gmail.deliver(from: from, subject: "Re: Seeded thread 0", body: "Synthetic reply.", labels: labels,
                                  threadID: thread)
            }
            let events = EventLog()
            let context = RunnerContext(account: h.account, store: h.store, syncer: syncer, api: h.gmail,
                                        clock: h.clock, jitter: .zero, emit: { events.append($0) }, pokeDrainer: {},
                                        isReachable: { true }, labelsFreshness: LabelsFreshness())
            try await SnoozeRunner(context).reconcile(account: h.account, now: due.addingTimeInterval(30))
            let fired = events.all.filter { if case .reminderFired = $0 { return true } else { return false } }
            let mine = variant != "other"
            #expect(fired.count == (mine ? 1 : 0), "\(variant)")
            #expect(try h.inbox().contains(thread) == mine, "\(variant): returned when due, or ended by the reply")
            #expect(try snoozeCache(h, thread) == nil, "\(variant)")
        }
    }

    @Test func anAutoReplyIsTakenBackOutOfTheInbox() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        let stamp = await h.snoozeOnServer(thread, until: h.clock.now.addingTimeInterval(86_400), kind: .reminder,
                                           condition: .ifNoReply)
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("cached") { try snoozeCache(h, thread) != nil }
        let auto = await h.gmail.deliver(from: "Bob Example <bob@example.com>", subject: "Out of office",
                                         body: "Synthetic auto-reply.", threadID: thread,
                                         extraHeaders: [GmailHeader(name: "Auto-Submitted", value: "auto-replied")])
        _ = try await engine.syncNow(h.account, reason: "test")
        h.clock.advance(to: h.clock.now.addingTimeInterval(SnoozeRunner.replyCheckInterval + 1))
        try await eventually("auto-reply out of the Inbox on Gmail") {
            !((await h.gmail.labelIDs(ofMessage: auto.messageID)) ?? []).contains("INBOX")
        }
        #expect((await h.serverLabels(ofThread: thread)).contains(try #require(await h.gmail.labelID(named: stamp))))
        await engine.stop()
    }

    @Test func somedayNeverReturns() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        let stamp = await h.snoozeOnServer(thread, until: ScheduleLabel.somedayDue, kind: .reminder)
        #expect(stamp == "OpenHuman/Reminder/Someday")
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("cached") { try snoozeCache(h, thread) != nil }
        h.clock.advance(to: h.clock.now.addingTimeInterval(400 * 86_400))
        try await h.waitForSyncs(engine, 3)
        try await h.waitForSchedulerIdle(engine, passes: 2)
        #expect(await h.gmail.callCount(.batchModify) == 0)
        #expect(!(await h.serverLabels(ofThread: thread)).contains("INBOX"))
        await engine.stop()
    }

    @Test func offlineAtTheDueTimeItReturnsAnywayUnlessAnotherDeviceMovedIt() async throws {
        for moved in [false, true] {
            let h = try await EngineHarness()
            let thread = h.threads[0]
            let due = h.clock.now.addingTimeInterval(600)
            let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
            // Why: the first sync lists only the Inbox, so the thread is stored before the reminder takes it out
            try await syncer.sync(reason: "launch")
            let stamp = await h.snoozeOnServer(thread, until: due, kind: .reminder)
            try await syncer.sync(reason: "test")
            let events = EventLog()
            let offline = RunnerContext(account: h.account, store: h.store, syncer: syncer, api: h.gmail, clock: h.clock,
                                        jitter: .zero, emit: { events.append($0) }, pokeDrainer: {}, isReachable: { false },
                                        labelsFreshness: LabelsFreshness())
            try await SnoozeRunner(offline).reconcile(account: h.account, now: due.addingTimeInterval(30))
            let woke = events.all.filter { if case .reminderFired = $0 { return true } else { return false } }
            #expect(woke.count == 1, "moved: \(moved)")
            #expect(try h.inbox().contains(thread), "shown at once, before Gmail confirms")
            var later: String?
            if moved {
                let name = ScheduleLabel(kind: .reminder, due: due.addingTimeInterval(86_400)).name
                let id = await h.gmail.addUserLabel(name)
                let stampID = try #require(await h.gmail.labelID(named: stamp))
                for message in await h.gmail.messageIDs(inThread: thread) {
                    await h.gmail.modifyLabels(messageID: message, add: [id], remove: [stampID])
                }
                later = id
            }
            h.clock.advance(to: due.addingTimeInterval(31))
            let drainer = OperationDrainer(account: h.account, store: h.store, api: h.gmail, clock: h.clock,
                                           storeClock: h.clock, ownerID: "test-owner", emit: { _ in }, onApplied: { _ in })
            await drainer.drainOnce()
            let labels = await h.serverLabels(ofThread: thread)
            #expect(labels.contains("INBOX") != moved, "moved: \(moved)")
            if let later { #expect(labels.contains(later)) }
        }
    }

    @Test func notComposedNothingWakes() async throws {
        let h = try await EngineHarness()
        let thread = h.threads[0]
        let wake = h.clock.now.addingTimeInterval(120)
        _ = await h.snoozeOnServer(thread, until: wake)
        let engine = h.engine(schedulers: [.reminder])
        await engine.setTestSeams(jitter: .zero)
        await engine.start()
        try await h.waitForSyncs(engine)
        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("cached") { try snoozeCache(h, thread)?.wakeAt == wake }
        h.clock.advance(to: wake.addingTimeInterval(600))
        try await h.waitForSyncs(engine, 3)
        try await h.waitForSchedulerIdle(engine, passes: 2)
        #expect(try snoozeCache(h, thread)?.wakeAt == wake)
        #expect(await h.gmail.callCount(.batchModify) == 0)
        await engine.stop()
    }

    @Test func aSwitchTurnedOffNeverLeavesMailOutsideTheInbox() async throws {
        let variants: [(snooze: Bool, reminders: Bool)] = [(false, true), (true, false), (false, false)]
        for variant in variants {
            let label = "snooze on: \(variant.snooze), reminders on: \(variant.reminders)"
            let h = try await EngineHarness()
            let snoozed = h.threads[0], reminded = h.threads[1]
            let wake = h.clock.now.addingTimeInterval(120)
            _ = await h.snoozeOnServer(snoozed, until: wake)
            _ = await h.snoozeOnServer(reminded, until: wake, kind: .reminder)
            try h.store.setSetting(.schedulerSnoozeEnabled, variant.snooze, scope: .global)
            try h.store.setSetting(.schedulerRemindersEnabled, variant.reminders, scope: .global)
            let engine = h.engine()
            await engine.setTestSeams(jitter: .zero)
            await engine.start()
            try await h.waitForSyncs(engine)
            _ = try await engine.syncNow(h.account, reason: "test")
            try await eventually("cached (\(label))") {
                try snoozeCache(h, snoozed)?.wakeAt == wake && snoozeCache(h, reminded)?.wakeAt == wake
            }
            h.clock.advance(to: wake.addingTimeInterval(1))
            try await eventually("both back on Gmail (\(label))") {
                let first = await h.serverLabels(ofThread: snoozed)
                let second = await h.serverLabels(ofThread: reminded)
                return first.contains("INBOX") && second.contains("INBOX")
            }
            await engine.stop()
        }
    }
}
