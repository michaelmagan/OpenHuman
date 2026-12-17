import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// Drafts whose HTML version Gmail sends by attachment ID, stored by a build that read them while that part could not be
// downloaded: the local copy holds the plain-text version as HTML under the message id Gmail still has
@Suite struct DraftBodyPartRefreshTests {
    // What such a build stored for this Gmail draft; `listedAsFile` adds the body.html file earlier builds listed
    private static func storeDegraded(_ store: MailStore, account: AccountID, gmailDraftID: String, gmail: FakeGmail,
                                      listedAsFile: Bool) async throws -> RemoteDraftUpsert {
        let unread = try await gmail.getDraft(id: gmailDraftID, format: .full)
        var degraded = try GmailMapper.remoteDraft(unread)
        if listedAsFile {
            degraded.content.attachments = [
                DraftAttachment(filename: "body.html", mimeType: "text/html", size: AttachmentBodyFixture.html.utf8.count,
                                isInline: false, remotePartID: "1", remoteMessageID: degraded.gmailMessageID.rawValue),
            ]
        }
        try store.reconcileRemoteDrafts([degraded], account: account, complete: false)
        return degraded
    }

    @Test(arguments: [false, true])
    func aDraftStoredWithoutItsHTMLVersionIsReadWholeOnTheNextRefresh(listedAsFile: Bool) async throws {
        let h = try SyncHarness()
        await h.gmail.seedInbox(count: 2)
        let remote = await h.gmail.seedDraft(subject: "Itinerary", body: "First version.")
        try await h.syncer.sync(reason: "launch")
        try await h.syncer.refreshDrafts()
        let before = try #require(try h.store.drafts(account: h.account, states: [.editing], limit: 10).first)

        let replaced = try #require(await h.gmail.replaceDraft(id: remote.draftID,
                                                                payload: AttachmentBodyFixture.alternative(),
                                                                attachments: AttachmentBodyFixture.served))
        _ = try await Self.storeDegraded(h.store, account: h.account, gmailDraftID: remote.draftID, gmail: h.gmail,
                                         listedAsFile: listedAsFile)
        let stored = try #require(try h.store.draft(before.id))
        #expect(stored.gmailMessageID?.rawValue == replaced)
        #expect(!stored.content.bodyHTML.contains("every stop"))

        try await h.syncer.refreshDrafts()
        let after = try #require(try h.store.draft(before.id))
        #expect(after.gmailMessageID?.rawValue == replaced && after.state == .editing)
        #expect(after.content.bodyHTML.contains("every stop"), "the whole copy replaces the one without the part")
        #expect(after.content.bodyText == AttachmentBodyFixture.text)
        #expect(after.content.attachments.isEmpty, "no body.html file is left to send")
        #expect(after.localVersion > stored.localVersion, "an open composer sees that the content was replaced")
        #expect(!after.isDirty)

        try await h.syncer.refreshDrafts()
        let again = try #require(try h.store.draft(before.id))
        #expect(again.localVersion == after.localVersion, "a whole copy is not rewritten again")
    }

    @Test func aWholeDraftIsNotTakenForOneWithoutItsPart() throws {
        let unread = GmailMessage(id: "dm1", threadId: "t1", payload: AttachmentBodyFixture.alternative())
        let degraded = try GmailMapper.remoteDraft(GmailDraft(id: "d1", message: unread)).content
        #expect(DegradedDraftBody.mayBe(degraded))
        #expect(DegradedDraftBody.matches(degraded, unfilled: unread))

        let whole = DraftContent(to: [EmailAddress(email: "bob@example.com")], cc: [], bcc: [], subject: "Itinerary",
                                 bodyHTML: AttachmentBodyFixture.html, bodyText: AttachmentBodyFixture.text,
                                 attachments: [])
        #expect(!DegradedDraftBody.mayBe(whole))
        #expect(!DegradedDraftBody.matches(whole, unfilled: unread))

        let inline = GmailMessage(id: "dm2", threadId: "t1", payload: GoogleInviteFixture.payload())
        let read = try GmailMapper.remoteDraft(GmailDraft(id: "d2", message: inline)).content
        #expect(!DegradedDraftBody.matches(read, unfilled: inline), "a draft Gmail sent whole is never held")
    }

    @Test func aFlowedTextOnlyDraftIsHeldOnlyWhileItsTextIsMissing() throws {
        let text = "Hello Bob,\r\nthe plan is fixed."
        let headers = [GmailHeader(name: "From", value: "me@example.com"), GmailHeader(name: "To", value: "bob@example.com"),
                       GmailHeader(name: "Subject", value: "Plan"), GmailHeader(name: "MIME-Version", value: "1.0"),
                       GmailHeader(name: "Content-Type", value: "text/plain; charset=\"UTF-8\"; format=flowed")]
        let payload = GmailMessagePart(partId: "", mimeType: "text/plain", filename: "", headers: headers,
                                       body: GmailMessagePartBody(attachmentId: "ATT-flowed", size: text.utf8.count))
        let unread = GmailMessage(id: "dm3", threadId: "t3", payload: payload)
        let degraded = try GmailMapper.remoteDraft(GmailDraft(id: "d3", message: unread)).content
        #expect(DegradedDraftBody.mayBe(degraded))
        #expect(DegradedDraftBody.matches(degraded, unfilled: unread))

        var filled = degraded
        filled.bodyText = text
        #expect(filled.bodyHTML.isEmpty)
        #expect(!DegradedDraftBody.matches(filled, unfilled: unread), "a correctly filled text-only draft is not held")
    }

    @Test func aMarkedSendWhoseLocalCopyLacksTheHTMLVersionIsHeldAndGmailsCopyKept() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, _) = try await MarkerAndScheduleTests.agentDraftOnGmail(h)
        let gmailDraftID = try #require(try h.draft(id).gmailDraftID).rawValue
        let replaced = try #require(await h.gmail.replaceDraft(id: gmailDraftID,
                                                                payload: AttachmentBodyFixture.alternative(),
                                                                attachments: AttachmentBodyFixture.served))
        _ = try await Self.storeDegraded(h.store, account: h.account, gmailDraftID: gmailDraftID, gmail: h.gmail,
                                         listedAsFile: false)
        let degraded = try h.draft(id)
        #expect(degraded.gmailMessageID?.rawValue == replaced && degraded.origin == .cli)
        #expect(!degraded.content.bodyHTML.contains("every stop"))
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().failed == 1)
        #expect(await h.gmail.callCount(.updateDraft) == 0, "Gmail's whole copy is not overwritten")
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "remote_changed")
        #expect(events.sendFailures.map(\.0) == [id])
        let onGmail = try await h.gmail.getDraft(id: gmailDraftID, format: .metadata)
        #expect(onGmail.message?.id == replaced)

        try await h.syncer.refreshDrafts()
        let held = try h.draft(id)
        #expect(held.content.bodyHTML.contains("every stop"), "the refresh reads the whole copy")
        #expect(held.state == .failed && held.lastError == MailStore.remoteChangedSendError)
        #expect(try await h.sentOnGmail().isEmpty)
    }
}
