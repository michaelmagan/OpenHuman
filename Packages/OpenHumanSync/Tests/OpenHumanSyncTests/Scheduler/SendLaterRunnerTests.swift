import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Synchronization
import Testing
@testable import OpenHumanSync

@Suite struct SendLaterRunnerTests {
    private func scheduleOnServer(_ h: EngineHarness, at sendAt: Date, origin: String? = nil) async throws -> String {
        let draft = try await h.gmail.createDraft(rawRFC822: rawDraft(sendAt: sendAt, origin: origin), threadID: nil)
        try await stampLabels(h, draft, at: sendAt)
        return draft.id
    }

    private func stampLabels(_ h: EngineHarness, _ draft: GmailDraft, at sendAt: Date) async throws {
        let stamp = ScheduleLabel(kind: .scheduled, due: sendAt).name
        var marker = await h.gmail.labelID(named: OHGmailLabels.scheduled)
        if marker == nil { marker = await h.gmail.addUserLabel(OHGmailLabels.scheduled) }
        var stampID = await h.gmail.labelID(named: stamp)
        if stampID == nil { stampID = await h.gmail.addUserLabel(stamp) }
        let message = try #require(draft.message?.id)
        await h.gmail.modifyLabels(messageID: message, add: [try #require(marker), try #require(stampID)])
    }

    private func sendOps(_ h: EngineHarness, _ draft: DraftID) throws -> [OperationItem] {
        try h.ops().filter { if case let .sendDraft(id) = $0.payload { return id == draft } else { return false } }
    }

    @Test func aDraftScheduledElsewhereIsQueuedOnceDuePlusJitter() async throws {
        let h = try await EngineHarness()
        let sendAt = h.clock.now.addingTimeInterval(600)
        let gmailDraft = try await scheduleOnServer(h, at: sendAt)
        let engine = h.engine()
        await engine.setTestSeams(jitter: .seconds(5))
        await engine.start()
        try await h.waitForSyncs(engine)
        let id = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(gmailDraft)))
        #expect(try h.store.draft(id)?.state == .scheduled)
        #expect(try h.store.draft(id)?.sendAt == sendAt)
        let scheduler = try #require(await engine.scheduler(for: h.account))

        h.clock.advance(to: sendAt.addingTimeInterval(4))
        try await eventually("armed for due + jitter") { await scheduler.nextFire == sendAt.addingTimeInterval(5) }
        #expect(try sendOps(h, id).isEmpty)

        h.clock.advance(to: sendAt.addingTimeInterval(5))
        try await eventually("queued") { try !sendOps(h, id).isEmpty }
        let op = try #require(try sendOps(h, id).first)
        #expect(op.origin == .scheduler)
        #expect(op.dependsOn == nil)
        try await eventually("sent") { try h.store.operation(op.id)?.status == .succeeded }
        #expect(try h.store.draft(id)?.state == .sent)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        try await h.expectOneCleanSentMessage()
        let passes = await scheduler.passes
        await scheduler.poke()
        try await eventually("another pass") {
            let idle = await scheduler.nextFire != nil
            return await scheduler.passes > passes && idle
        }
        #expect(try sendOps(h, id).count == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(await h.gmail.callCount(.sendMessage) == 0)
        await engine.stop()
    }

    @Test func anUnreviewedAgentDraftNeedsReviewAndAMissedOneNeedsConfirmation() async throws {
        let h = try await EngineHarness()
        let agent = try await scheduleOnServer(h, at: h.clock.now.addingTimeInterval(120), origin: "agent")
        let missed = try await scheduleOnServer(h, at: h.clock.now.addingTimeInterval(-2 * 86_400))
        let engine = h.engine()
        await engine.setTestSeams(jitter: .zero)
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        let agentID = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(agent)))
        let missedID = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(missed)))
        #expect(try h.store.draft(agentID)?.reviewState == .pending)

        try await eventually("missed") { try h.store.draft(missedID)?.state == .failed }
        #expect(try h.store.draft(missedID)?.lastError == "scheduled time passed while Mail was closed")
        h.clock.advance(by: .seconds(180))
        try await eventually("agent draft held") { try h.store.draft(agentID)?.state != .scheduled }
        #expect(try h.store.draft(agentID)?.lastError == "needs review")
        try await eventually("needs-confirmation events") { Set(events.needsConfirmation).isSuperset(of: [agentID, missedID]) }
        #expect(try sendOps(h, agentID).isEmpty && sendOps(h, missedID).isEmpty)
        await engine.stop()
    }

    @Test func aDraftCarryingOnlyTheSendAtHeaderNeedsConfirmationAndIsNeverSent() async throws {
        let h = try await EngineHarness()
        let sendAt = h.clock.now.addingTimeInterval(60)
        let planted = try await h.gmail.createDraft(rawRFC822: rawDraft(sendAt: sendAt), threadID: nil)
        let engine = h.engine()
        await engine.setTestSeams(jitter: .zero)
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        let id = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(planted.id)))
        #expect(try h.store.draft(id)?.origin == .user)

        h.clock.advance(to: sendAt.addingTimeInterval(1))
        try await eventually("needs confirmation") { events.needsConfirmation.contains(id) }
        #expect(try h.store.draft(id)?.state == .failed)
        #expect(try h.store.draft(id)?.lastError == "scheduled outside OpenHuman")
        #expect(try sendOps(h, id).isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(await h.gmail.callCount(.sendMessage) == 0)
        await engine.stop()
    }

    @Test func aDraftEditedElsewhereIsRefreshedAndSentAtItsNewTimeWithItsNewBody() async throws {
        let h = try await EngineHarness()
        let sendAt = h.clock.now.addingTimeInterval(600)
        let gmailDraft = try await scheduleOnServer(h, at: sendAt)
        let engine = h.engine()
        await engine.setTestSeams(jitter: .seconds(5))
        await engine.start()
        try await h.waitForSyncs(engine)
        let id = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(gmailDraft)))

        let later = sendAt.addingTimeInterval(600)
        let edited = try await h.gmail.updateDraft(id: gmailDraft, rawRFC822: rawDraft(body: "Edited elsewhere.", sendAt: later),
                                                   threadID: nil)
        try await stampLabels(h, edited, at: later)
        h.clock.advance(to: sendAt.addingTimeInterval(5))
        try await eventually("moved to the later time") { try h.store.draft(id)?.sendAt == later }
        #expect(try sendOps(h, id).isEmpty)
        #expect(try h.store.draft(id)?.content.bodyText?.contains("Edited elsewhere.") == true)

        h.clock.advance(to: later.addingTimeInterval(5))
        try await eventually("queued at the new time") { try sendOps(h, id).count == 1 }
        try await eventually("sent") { try sendOps(h, id).first?.status == .succeeded }
        try await h.expectOneCleanSentMessage()
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(try await h.rawOnGmail(sent).contains("Edited elsewhere."))
        await engine.stop()
    }

    @Test func theResourceCheckStopsOnAMessageThisProcessHasNotReadOrAConsumedDraft() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        try await syncer.sync(reason: "test")
        let sendAt = h.clock.now.addingTimeInterval(60)
        let gmailDraft = try await scheduleOnServer(h, at: sendAt)
        try await syncer.refreshDrafts()
        let row = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(gmailDraft)))
        let context = RunnerContext(account: h.account, store: h.store, syncer: syncer, api: h.gmail, clock: h.clock,
                                    jitter: .zero, emit: { _ in }, pokeDrainer: {}, isReachable: { true },
                                    labelsFreshness: LabelsFreshness())
        let preflight = ScheduleGuard(context)
        #expect(try await preflight.confirmScheduledSend(row) == .proceed)

        let edited = try await h.gmail.updateDraft(id: gmailDraft, rawRFC822: rawDraft(body: "Edited.", sendAt: sendAt), threadID: nil)
        try await stampLabels(h, edited, at: sendAt)
        #expect(try await preflight.confirmScheduledSend(row) == .stop("edited elsewhere"))
        let refreshed = try #require(try h.store.draft(row.id))
        #expect(try await preflight.confirmScheduledSend(refreshed) == .proceed)

        _ = try await h.gmail.updateDraft(id: gmailDraft, rawRFC822: rawDraft(sendAt: sendAt.addingTimeInterval(60)),
                                          threadID: nil)
        #expect(try await preflight.confirmScheduledSend(refreshed) == .stop("schedule changed elsewhere"))

        try await h.gmail.deleteDraft(id: gmailDraft)
        #expect(try await preflight.confirmScheduledSend(refreshed) == .stop("consumed elsewhere"))
    }

    private func dueDraft(_ h: EngineHarness, _ syncer: AccountSyncer) async throws -> (DraftID, Date) {
        try await syncer.sync(reason: "test")
        let sendAt = h.clock.now.addingTimeInterval(60)
        let gmailDraft = try await scheduleOnServer(h, at: sendAt)
        try await syncer.refreshDrafts()
        let row = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(gmailDraft)))
        #expect(row.state == .scheduled && !row.isDirty)
        return (row.id, try #require(row.sendAt))
    }

    private func runner(_ h: EngineHarness, _ syncer: AccountSyncer, editing: EditingFlag,
                        events: EventLog = EventLog(), reachable: EditingFlag? = nil) -> SendLaterRunner {
        let context = RunnerContext(account: h.account, store: h.store, syncer: syncer, api: h.gmail, clock: h.clock,
                                    jitter: .zero, emit: { events.append($0) }, pokeDrainer: {},
                                    isReachable: { reachable?.isOn ?? true },
                                    labelsFreshness: LabelsFreshness())
        return SendLaterRunner(context, isDraftBeingEdited: { _ in editing.isOn })
    }

    @Test func aDueDraftOpenInAComposerWaitsUntilTheComposerCloses() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        let editing = EditingFlag()
        let runner = runner(h, syncer, editing: editing)

        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))
        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(61))
        #expect(try sendOps(h, id).isEmpty)
        #expect(try h.store.draft(id)?.state == .scheduled)

        editing.set(false)
        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(62))
        #expect(try sendOps(h, id).count == 1)
        #expect(try h.store.draft(id)?.state == .sending)
    }

    @Test func theEngineHoldsADueDraftOpenInAComposerAndSendsItWhenTheComposerCloses() async throws {
        let h = try await EngineHarness()
        let sendAt = h.clock.now.addingTimeInterval(600)
        let gmailDraft = try await scheduleOnServer(h, at: sendAt)
        let openDrafts = OpenDraftRegistry()
        let engine = h.engine()
        await engine.setTestSeams(jitter: .zero, openDrafts: openDrafts)
        await engine.start()
        try await h.waitForSyncs(engine)
        let id = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(gmailDraft)))
        let scheduler = try #require(await engine.scheduler(for: h.account))
        openDrafts.opened(id)

        h.clock.advance(to: sendAt.addingTimeInterval(1))
        try await eventually("a pass after the send time kept it waiting") {
            guard let next = await scheduler.nextFire else { return false }
            return next > sendAt
        }
        #expect(try sendOps(h, id).isEmpty, "held while a composer has it open")
        #expect(try h.store.draft(id)?.state == .scheduled)

        openDrafts.closed(id)
        try await eventually("queued once the composer closed, without waiting for the retry") {
            try !sendOps(h, id).isEmpty
        }
        try await eventually("sent") { try h.store.draft(id)?.state == .sent }
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        await engine.stop()
    }

    // The passes that started a hold
    private func heldOpen(_ events: EventLog) -> [DraftID] {
        events.all.compactMap { if case .scheduledSendHeldOpen(let id, _, true) = $0 { return id } else { return nil } }
    }

    // Every held pass, with the send time it reported
    private func heldPasses(_ events: EventLog) -> [(DraftID, Date)] {
        events.all.compactMap {
            if case let .scheduledSendHeldOpen(id, dueAt, _) = $0 { return (id, dueAt) } else { return nil }
        }
    }

    private func heldOpenExpired(_ events: EventLog) -> [DraftID] {
        events.all.compactMap { if case let .scheduledSendHeldOpenExpired(id) = $0 { return id } else { return nil } }
    }

    private func needsConfirmation(_ events: EventLog) -> [DraftID] {
        events.all.compactMap { if case let .scheduledSendNeedsConfirmation(id) = $0 { return id } else { return nil } }
    }

    @Test func aComposerLeftOpenIsAnnouncedOnceAndClosingItWithinTheLimitSends() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        let editing = EditingFlag()
        let events = EventLog()
        let runner = runner(h, syncer, editing: editing, events: events)
        let limit: TimeInterval = SendLaterRunner.heldOpenLimit.timeInterval

        for seconds: TimeInterval in [1, 61, 121, 900, limit - 1] {
            try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(seconds))
        }
        #expect(heldOpen(events) == [id], "the hold is announced as new once, when it starts")
        let passes = heldPasses(events)
        #expect(passes.count == 5 && passes.allSatisfy { $0.0 == id && $0.1 == sendAt },
                "every held pass reports it, so the app can show the notice again")
        #expect(needsConfirmation(events).isEmpty && heldOpenExpired(events).isEmpty)
        #expect(try sendOps(h, id).isEmpty, "no idle limit sends a draft whose composer is open")
        #expect(try h.store.draft(id)?.state == .scheduled)

        editing.set(false)
        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(limit))
        #expect(try sendOps(h, id).count == 1)
        #expect(heldOpen(events) == [id])
    }

    @Test func aDraftHeldOpenPastTheLimitNeedsAttentionAndIsNotSentWhenItsComposerCloses() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        let editing = EditingFlag()
        let events = EventLog()
        let runner = runner(h, syncer, editing: editing, events: events)
        let limit: TimeInterval = SendLaterRunner.heldOpenLimit.timeInterval

        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))
        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(limit))
        #expect(try h.store.draft(id)?.state == .scheduled, "the limit counts from the announced hold")

        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(1 + limit))
        let row = try #require(try h.store.draft(id))
        #expect(row.state == .failed && row.lastError == SendLaterRunner.heldOpenReason)
        #expect(heldOpenExpired(events) == [id], "named, so the app can replace the waiting notice")
        #expect(needsConfirmation(events).isEmpty)

        editing.set(false)
        for hours in [1.0, 6] {
            try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(hours * 3600))
        }
        #expect(try sendOps(h, id).isEmpty, "closing the composer never sends it this late with no warning or undo")
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(heldOpen(events) == [id])
    }

    @Test func aHoldThatEndedWithinTheLimitIsNotBlamedForALaterMissedSend() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        let editing = EditingFlag()
        let reachable = EditingFlag()
        let events = EventLog()
        let runner = runner(h, syncer, editing: editing, events: events, reachable: reachable)
        let limit: TimeInterval = SendLaterRunner.heldOpenLimit.timeInterval

        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))
        #expect(heldOpen(events) == [id])

        // The composer closes within the limit, but the Mac is offline, so this pass sends nothing
        editing.set(false)
        reachable.set(false)
        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(300))
        #expect(try sendOps(h, id).isEmpty)

        reachable.set(true)
        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(limit + 600))
        #expect(try sendOps(h, id).count == 1, "sent once back online, as before the hold existed")
        #expect(heldOpenExpired(events).isEmpty && needsConfirmation(events).isEmpty)
        #expect(try h.store.draft(id)?.lastError != SendLaterRunner.heldOpenReason)
    }

    // A relaunch or a rebuilt runtime makes a new runner. The held-open limit still counts from the first notice
    @Test func theHeldOpenLimitCountsFromTheFirstNoticeAcrossANewRunner() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        let editing = EditingFlag()
        let events = EventLog()
        let limit: TimeInterval = SendLaterRunner.heldOpenLimit.timeInterval
        let before = runner(h, syncer, editing: editing, events: events)
        try await before.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))
        #expect(heldOpen(events) == [id])

        let after = runner(h, syncer, editing: editing, events: events)
        try await after.reconcile(account: h.account, now: sendAt.addingTimeInterval(600))
        #expect(heldOpen(events) == [id], "not announced as new again")
        #expect(try h.store.draft(id)?.state == .scheduled)
        try await after.reconcile(account: h.account, now: sendAt.addingTimeInterval(1 + limit))
        let row = try #require(try h.store.draft(id))
        #expect(row.state == .failed && row.lastError == SendLaterRunner.heldOpenReason)
        #expect(heldOpenExpired(events) == [id])
        let stored = try h.store.setting(SendLaterRunner.heldOpenKey, scope: .account(h.account))
        #expect(stored.isEmpty, "a hold that ended is forgotten in the store too")
        #expect(try sendOps(h, id).isEmpty)
    }

    @Test func aHoldClosedWithinTheLimitSendsOnANewRunner() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        let editing = EditingFlag()
        let events = EventLog()
        let before = runner(h, syncer, editing: editing, events: events)
        try await before.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))

        editing.set(false)
        let after = runner(h, syncer, editing: editing, events: events)
        try await after.reconcile(account: h.account, now: sendAt.addingTimeInterval(600))
        #expect(try sendOps(h, id).count == 1)
        #expect(heldOpenExpired(events).isEmpty && needsConfirmation(events).isEmpty)
    }

    // A Discard or Delete takes the schedule off when its undo window starts. A crash inside the window leaves a plain
    // draft, which the next runner (as after a relaunch) never sends
    @Test func aDraftUnscheduledForADiscardIsNotSentByTheNextRunner() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        try h.store.cancelScheduledSend(id)

        let editing = EditingFlag()
        editing.set(false)
        let events = EventLog()
        let relaunched = runner(h, syncer, editing: editing, events: events)
        for seconds: TimeInterval in [1, 600, 3_600] {
            try await relaunched.reconcile(account: h.account, now: sendAt.addingTimeInterval(seconds))
        }
        let row = try #require(try h.store.draft(id))
        #expect(row.state == .editing && row.sendAt == nil)
        #expect(try sendOps(h, id).isEmpty)
        #expect(needsConfirmation(events).isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
    }

    // A draft that came due while Mail was not running, and that nothing held, is sent when Mail starts within a day
    @Test func aDraftThatCameDueWhileMailWasClosedSendsAtLaunch() async throws {
        let h = try await EngineHarness()
        let sendAt = h.clock.now.addingTimeInterval(60)
        let gmailDraft = try await scheduleOnServer(h, at: sendAt)
        h.clock.advance(to: sendAt.addingTimeInterval(2 * 3_600))
        let engine = h.engine()
        await engine.setTestSeams(jitter: .zero)
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        let id = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(gmailDraft)))

        try await eventually("sent") { try h.store.draft(id)?.state == .sent }
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(!events.needsConfirmation.contains(id))
        await engine.stop()
    }

    @Test func aDraftRescheduledWhileTheRunnerChecksGmailIsNotSentOnItsOldTime() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        let editing = EditingFlag()
        editing.set(false)
        let runner = runner(h, syncer, editing: editing)
        let later = sendAt.addingTimeInterval(86_400)
        let store = h.store
        // The reschedule lands after the runner read the due list, during its check of the Gmail draft
        await h.gmail.afterNext(.getDraft) { _ in _ = try? store.scheduleSend(id, at: later) }

        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))
        #expect(try sendOps(h, id).isEmpty)
        let row = try #require(try h.store.draft(id))
        #expect(row.state == .scheduled && row.sendAt == ScheduleStamp.floorToMinute(later))
        #expect(await h.gmail.callCount(.sendDraft) == 0)
    }

    @Test func aRescheduleSyncedWhileTheRunnerChecksGmailIsRefusedByTheSendTimeItRead() async throws {
        let h = try await EngineHarness()
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let (id, sendAt) = try await dueDraft(h, syncer)
        let editing = EditingFlag()
        editing.set(false)
        let runner = runner(h, syncer, editing: editing)
        let later = sendAt.addingTimeInterval(86_400)
        let (store, account) = (h.store, h.account)
        // The new time lands already uploaded, as a reschedule from another device does. The row is not dirty, so only
        // the send time read with the due list can refuse the old schedule
        await h.gmail.afterNext(.getDraft) { _ in
            _ = try? store.scheduleSend(id, at: later)
            guard let row = try? store.draft(id), let gmailDraft = row.gmailDraftID, let message = row.gmailMessageID,
                  let claimed = try? store.claimReadyOperations(account: account, now: .distantFuture, limit: 100,
                                                                ownerID: "test")
            else { return }
            for op in claimed where op.kind == .upsertDraft {
                try? store.complete(op.id, outcome: .draftSaved(gmailDraftID: gmailDraft, gmailMessageID: message,
                                                                version: row.localVersion))
            }
        }

        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))
        let row = try #require(try h.store.draft(id))
        #expect(!row.isDirty, "synced, so the dirty check alone would not have stopped the send")
        #expect(row.state == .scheduled && row.sendAt == ScheduleStamp.floorToMinute(later))
        #expect(try sendOps(h, id).isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
    }

    @Test func aScheduledDraftWhoseUploadFailedForGoodIsFlaggedOnceDue() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let draft = try h.newDraft()
        try await h.upload(draft, drainer: drainer)
        try h.store.scheduleSend(draft, at: h.clock.now.addingTimeInterval(3600))
        let sendAt = try #require(try h.draft(draft).sendAt)
        let context = RunnerContext(account: h.account, store: h.store, syncer: h.syncer, api: try h.client,
                                    clock: h.clock, jitter: .zero, emit: { events.append($0) }, pokeDrainer: {},
                                    isReachable: { true }, labelsFreshness: LabelsFreshness())
        let runner = SendLaterRunner(context)
        func flagged() -> [DraftID] {
            events.all.compactMap { if case let .scheduledSendNeedsConfirmation(id) = $0 { return id } else { return nil } }
        }

        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))
        #expect(try h.draft(draft).state == .scheduled)
        #expect(flagged().isEmpty)

        let upload = try #require(try h.ops([.pending]).first { $0.kind == .upsertDraft })
        try h.store.fail(upload.id, code: "bad_request", message: "synthetic rejection", retryAt: nil)
        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(-1))
        #expect(try h.draft(draft).state == .scheduled)

        try await runner.reconcile(account: h.account, now: sendAt.addingTimeInterval(1))
        let row = try h.draft(draft)
        #expect(row.state == .failed)
        #expect(row.lastError == "scheduled send couldn't be saved to Gmail: synthetic rejection")
        #expect(flagged() == [draft])
        #expect(await h.gmail.callCount(.sendDraft) == 0)
    }
}

final class EditingFlag: Sendable {
    private let value = Mutex(true)
    var isOn: Bool { value.withLock { $0 } }
    func set(_ on: Bool) { value.withLock { $0 = on } }
}
