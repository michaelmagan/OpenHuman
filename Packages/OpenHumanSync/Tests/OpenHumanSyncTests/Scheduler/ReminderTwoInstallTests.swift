import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Synchronization
import Testing
@testable import OpenHumanSync

private final class FiredCount: Sendable {
    private let count = Mutex(0)
    func increment() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

/// Reminders are Gmail labels: one install sets, every install sees it, and the first to finish it removes the label.
@Suite struct ReminderTwoInstallTests {
    private struct Installs {
        let a: EngineHarness, b: EngineHarness
        let thread: String
        let due: Date
        let label: String

        func labelIDOnServer() async -> String? { await a.gmail.labelID(named: label) }

        func activeIDs(_ h: EngineHarness) throws -> [String] {
            try h.store.activeReminders(account: h.account, limit: 10).map(\.reminder.id)
        }

        func syncer(_ h: EngineHarness) -> AccountSyncer {
            AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        }

        func pull(_ h: EngineHarness) async throws {
            let syncer = syncer(h)
            try await syncer.refreshLabels()
            try await syncer.sync(reason: "test")
        }

        func context(_ h: EngineHarness, fired: FiredCount) -> RunnerContext {
            RunnerContext(account: h.account, store: h.store, syncer: syncer(h), api: h.gmail, clock: h.clock, jitter: .zero,
                          emit: { event in
                              if case .reminderFired = event { fired.increment() }
                          },
                          pokeDrainer: {}, isReachable: { true }, labelsFreshness: LabelsFreshness())
        }

        func pendingOps(_ h: EngineHarness) throws -> [OperationItem] { try h.ops([.pending, .inFlight]) }
    }

    private func installs(startB: Bool) async throws -> (Installs, MailEngine, MailEngine) {
        let a = try await EngineHarness()
        let b = try await EngineHarness(threads: 0, clock: a.clock, gmail: a.gmail)
        let engineA = a.engine(), engineB = b.engine()
        await engineA.start()
        try await a.waitForSyncs(engineA)
        if startB {
            await engineB.start()
            try await b.waitForSyncs(engineB)
        }
        let due = a.clock.now.addingTimeInterval(600)
        let p = Installs(a: a, b: b, thread: a.threads[0], due: due, label: ScheduleLabel(kind: .reminder, due: due).name)
        _ = try await engineA.perform(.setReminder(try a.ref(p.thread), dueAt: due, condition: .always), origin: .app)
        try await eventually("A wrote the label to Gmail") {
            let idle = try p.pendingOps(a).isEmpty
            let onServer = await p.labelIDOnServer()
            return idle && onServer != nil
        }
        if startB { _ = try await engineB.syncNow(b.account, reason: "test") } else { try await p.pull(b) }
        return (p, engineA, engineB)
    }

    @Test func theOtherInstallSeesTheReminderWithTheSameId() async throws {
        let (p, engineA, engineB) = try await installs(startB: false)
        let ids = try p.activeIDs(p.a)
        let idsB = try p.activeIDs(p.b)
        #expect(ids.count == 1 && ids == idsB)
        #expect(ReminderIdentity.isDerived(ids[0]))
        #expect(try p.b.store.activeReminders(account: p.b.account, limit: 10).first?.reminder.dueAt == p.due)
        #expect(try p.pendingOps(p.b).isEmpty, "seeing a reminder writes nothing")
        await engineA.stop()
        await engineB.stop()
    }

    @Test func theInstallThatFiresFirstWinsAndTheOtherDoesNothing() async throws {
        let (p, engineA, engineB) = try await installs(startB: false)
        let eventsA = EngineEvents(engineA)
        p.a.clock.advance(to: p.due)
        try await eventually("A fired") { eventsA.remindersFired.count == 1 }
        try await eventually("the label is gone from Gmail") {
            guard let id = await p.labelIDOnServer() else { return false }
            return !(await p.a.serverLabels(ofThread: p.thread)).contains(id)
        }

        let firedB = FiredCount()
        try await ReminderRunner(p.context(p.b, fired: firedB)).reconcile(account: p.b.account, now: p.due)
        #expect(firedB.value == 0)
        #expect(try p.activeIDs(p.b).isEmpty)
        #expect(try p.b.ops().isEmpty, "the later install queues no operation")
        #expect((await p.a.serverLabels(ofThread: p.thread)).contains("INBOX"))
        await engineA.stop()
        await engineB.stop()
    }

    @Test func aReminderSetOnOneInstallFiresOnTheOther() async throws {
        let (p, engineA, engineB) = try await installs(startB: true)
        await engineA.stop()
        let eventsB = EngineEvents(engineB)
        p.b.clock.advance(to: p.due)
        try await eventually("B fired the reminder A set") { eventsB.remindersFired.count == 1 }
        try await eventually("the label is gone from Gmail") {
            guard let id = await p.labelIDOnServer() else { return false }
            return !(await p.b.serverLabels(ofThread: p.thread)).contains(id)
        }
        #expect(try p.activeIDs(p.b).isEmpty)
        #expect((await p.b.serverLabels(ofThread: p.thread)).contains("INBOX"))
        await engineB.stop()
    }

    @Test func bothInstallsFiringAtOnceLeaveOneOutcome() async throws {
        let (p, engineA, engineB) = try await installs(startB: true)
        let eventsA = EngineEvents(engineA), eventsB = EngineEvents(engineB)
        p.a.clock.advance(to: p.due)
        try await eventually("each install is done with it") {
            let labelGone: Bool
            if let id = await p.labelIDOnServer() {
                let onThread = await p.a.serverLabels(ofThread: p.thread)
                labelGone = !onThread.contains(id)
            } else { labelGone = false }
            let aIdle = try p.pendingOps(p.a).isEmpty, bIdle = try p.pendingOps(p.b).isEmpty
            let aNone = try p.activeIDs(p.a).isEmpty, bNone = try p.activeIDs(p.b).isEmpty
            return labelGone && aIdle && bIdle && aNone && bNone
        }
        #expect(eventsA.remindersFired.count + eventsB.remindersFired.count >= 1)
        let labels = await p.a.serverLabels(ofThread: p.thread)
        #expect(labels.contains("INBOX"))
        _ = try await engineA.syncNow(p.a.account, reason: "test")
        _ = try await engineB.syncNow(p.b.account, reason: "test")
        #expect(try p.activeIDs(p.a).isEmpty && p.activeIDs(p.b).isEmpty)
        #expect(try p.a.store.thread(p.a.ref(p.thread))?.reminderAt == nil)
        #expect(try p.b.store.thread(p.b.ref(p.thread))?.reminderAt == nil)
        await engineA.stop()
        await engineB.stop()
    }

    @Test func aReminderOnlyStoredLocallyIsMigratedByTheRunnerAndThenSeenByTheOtherInstall() async throws {
        let a = try await EngineHarness()
        let b = try await EngineHarness(threads: 0, clock: a.clock, gmail: a.gmail)
        let thread = a.threads[0]
        let due = a.clock.now.addingTimeInterval(3_600)
        let syncerA = AccountSyncer(account: a.account, store: a.store, api: a.gmail, clock: a.clock)
        try await syncerA.refreshLabels()
        try await syncerA.sync(reason: "test")
        let ref = try a.ref(thread)
        try a.store.insertLegacyReminderForTesting(ref, dueAt: due, setAt: a.clock.now)
        let engineA = a.engine()
        await engineA.start()
        try await a.waitForSyncs(engineA)
        let label = ScheduleLabel(kind: .reminder, due: due).name
        try await eventually("the label reached Gmail") {
            guard let id = await a.gmail.labelID(named: label) else { return false }
            return (await a.serverLabels(ofThread: thread)).contains(id)
        }
        let id = try #require(try a.store.activeReminders(account: a.account, limit: 5).first?.reminder.id)
        #expect(ReminderIdentity.isDerived(id) && !id.isEmpty)

        let syncer = AccountSyncer(account: b.account, store: b.store, api: b.gmail, clock: b.clock)
        try await syncer.refreshLabels()
        try await syncer.sync(reason: "test")
        #expect(try b.store.activeReminders(account: b.account, limit: 5).map(\.reminder.id) == [id])
        let opsBefore = try a.ops().count
        _ = try await engineA.syncNow(a.account, reason: "test")
        #expect(try a.ops().count == opsBefore, "migration is not repeated")
        await engineA.stop()
    }
}
