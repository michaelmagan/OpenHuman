import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// A trash the drainer cancels instead of sending leaves the conversation where it was, so the scheduled reply it held
// goes back to its schedule, as it does when the user undoes the trash
@Suite struct CancelledMoveHoldTests {
    @Test func aStaleScheduledTrashTheDrainerCancelsReleasesTheHeldReply() async throws {
        let h = try await WriteHarness(clock: sendClock(), threads: 1)
        let thread = try #require(h.threads.first)
        let parent = try #require(await h.gmail.messageIDs(inThread: thread).last)
        let drainer = h.drainer(api: h.gmail)
        // Why: Gmail keeps a draft in the conversation only when it names its parent
        let parentID = "<\(parent)@fake.openhuman.invalid>"
        let id = try h.newDraft(subject: "Re: Seeded thread 0", headers: ["In-Reply-To": parentID, "References": parentID],
                                mode: .reply, replyTo: GmailMessageID(parent))
        let due = ScheduleStamp.floorToMinute(Date().addingTimeInterval(86_400))
        try h.store.scheduleSend(id, at: due)
        await drainer.drainOnce()
        let scheduled = try h.draft(id)
        #expect(scheduled.state == .scheduled)
        #expect(scheduled.thread == (try h.ref(thread)), "the reply is in the conversation")

        let receipt = try h.store.apply(.trash([try h.ref(thread)]), origin: .scheduler)
        let op = try #require(receipt.operationIDs.first)
        #expect(try h.draft(id).state == .failed, "the trash holds the reply")
        let calls = await h.gmail.callCount(.batchModify)

        h.instant.advance(by: OperationDrainer.staleScheduleAge + .seconds(60))
        await drainer.drainOnce()
        let cancelled = try #require(try h.store.operation(op))
        #expect(cancelled.status == .cancelled && cancelled.lastErrorCode == "stale_schedule")
        #expect(await h.gmail.callCount(.batchModify) == calls, "the stale trash is not sent")
        let released = try h.draft(id)
        #expect(released.state == .scheduled && released.lastError == nil && released.sendAt == scheduled.sendAt)
        #expect(try h.inbox() == [thread])
    }
}
