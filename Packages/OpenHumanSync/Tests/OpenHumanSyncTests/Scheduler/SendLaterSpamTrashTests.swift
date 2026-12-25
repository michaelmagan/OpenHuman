import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// A conversation moved to Trash or Spam on another device or in Gmail reaches Mail through sync. Its scheduled reply
// must not go out, the draft must stay, and moving the conversation back after the time passed must not send it late
@Suite struct SendLaterSpamTrashTests {
    private func scheduleReply(_ h: EngineHarness, thread: String, at sendAt: Date) async throws -> String {
        // A reply names its parent, as Gmail needs to keep the draft in the thread
        let parent = try #require(await h.gmail.messageIDs(inThread: thread).last)
        let threading = "In-Reply-To: <\(parent)@fake.openhuman.invalid>\r\nReferences: <\(parent)@fake.openhuman.invalid>"
        let raw = String(decoding: rawDraft(subject: "Re: Synthetic plan", sendAt: sendAt), as: UTF8.self)
            .replacingOccurrences(of: "MIME-Version: 1.0", with: "\(threading)\r\nMIME-Version: 1.0")
        let draft = try await h.gmail.createDraft(rawRFC822: Data(raw.utf8), threadID: thread)
        let stamp = ScheduleLabel(kind: .scheduled, due: sendAt).name
        var marker = await h.gmail.labelID(named: OHGmailLabels.scheduled)
        if marker == nil { marker = await h.gmail.addUserLabel(OHGmailLabels.scheduled) }
        var stampID = await h.gmail.labelID(named: stamp)
        if stampID == nil { stampID = await h.gmail.addUserLabel(stamp) }
        let message = try #require(draft.message?.id)
        let markerID = try #require(marker)
        let stampLabel = try #require(stampID)
        await h.gmail.modifyLabels(messageID: message, add: [markerID, stampLabel])
        return draft.id
    }

    private func sendOps(_ h: EngineHarness, _ draft: DraftID) throws -> [OperationItem] {
        try h.ops().filter { if case let .sendDraft(id) = $0.payload { return id == draft } else { return false } }
    }

    private func conversationHidden(_ h: EngineHarness, _ ref: ThreadRef) throws -> Bool {
        guard let detail = try h.store.threadDetail(ref.rowID) else { return false }
        let mail = detail.messages.filter { !$0.isDraft }
        return !mail.isEmpty && mail.allSatisfy { $0.inTrash || $0.inSpam }
    }

    // Why: `passes` counts a pass as it starts. The loop clears `nextFire` in the same step and sets it again only
    // after the pass, so a later count with `nextFire` set means a whole pass ran after the poke. `passes` is read
    // first: read the other way round, a stale `nextFire` from before the pass could pair with the new count
    private func anotherPass(_ scheduler: Scheduler) async throws {
        let passes = await scheduler.passes
        await scheduler.poke()
        try await eventually("another whole pass") {
            let count = await scheduler.passes
            let idle = await scheduler.nextFire != nil
            return count > passes && idle
        }
    }

    @Test(arguments: [false, true])
    func aMoveInGmailHoldsTheScheduledReplyAndMovingItBackLateDoesNotSendIt(spam: Bool) async throws {
        let h = try await EngineHarness()
        let first = await h.gmail.deliver(subject: "Synthetic plan", body: "Synthetic question.")
        let sendAt = h.clock.now.addingTimeInterval(600)
        let gmailDraft = try await scheduleReply(h, thread: first.threadID, at: sendAt)
        let engine = h.engine()
        await engine.setTestSeams(jitter: .zero)
        let events = EngineEvents(engine)
        await engine.start()
        try await h.waitForSyncs(engine)
        let id = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(gmailDraft)))
        let synced = try #require(try h.store.draft(id))
        #expect(synced.state == .scheduled)
        let thread = try #require(synced.thread, "a reply in the synced conversation")
        let scheduler = try #require(await engine.scheduler(for: h.account))

        // Gmail web moves the whole conversation, the draft included
        if spam {
            await h.gmail.modifyLabels(messageID: first.messageID, add: ["SPAM"], remove: ["INBOX"])
        } else {
            _ = try await h.gmail.trashThread(id: first.threadID)
        }
        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("the move synced") { try conversationHidden(h, thread) }
        try await anotherPass(scheduler)
        try await eventually("held") { try h.store.draft(id)?.state == .failed }
        let held = try #require(try h.store.draft(id))
        #expect(held.lastError == (spam ? ScheduledSendHold.spamReason : ScheduledSendHold.trashReason))
        #expect(held.sendAt == synced.sendAt, "the draft keeps its time")
        // Why: events reach the recorder through the engine's stream on another task, after the store write
        try await eventually("the hold is announced") { events.needsConfirmation.contains(id) }

        h.clock.advance(to: sendAt.addingTimeInterval(1))
        try await anotherPass(scheduler)
        #expect(try sendOps(h, id).isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 0)

        // Moved back after its time: it stays a draft that needs the user, and is not sent late
        if spam {
            await h.gmail.modifyLabels(messageID: first.messageID, add: ["INBOX"], remove: ["SPAM"])
        } else {
            _ = try await h.gmail.untrashThread(id: first.threadID)
        }
        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("the move back synced") { try !conversationHidden(h, thread) }
        try await anotherPass(scheduler)
        try await eventually("flagged as passed") { try h.store.draft(id)?.lastError == ScheduledSendHold.passedReason }
        let after = try #require(try h.store.draft(id))
        #expect(after.state == .failed)
        #expect(try sendOps(h, id).isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(await h.gmail.callCount(.sendMessage) == 0)
        await engine.stop()
    }
}
