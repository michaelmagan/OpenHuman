import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct DraftThreadDeleteTests {
    private func draftMessage(_ id: String, thread: String, minutes: Int = 10) -> MessageUpsert {
        .fixture(id, thread: thread, minutes: minutes, labels: ["DRAFT"], from: "me@example.com", fromName: "Me")
    }

    private func gmailMessageID(_ f: MutationFixture, _ id: DraftID) throws -> String {
        try #require(try f.draftRow(id)["gmail_message_id"] as String?)
    }

    private func deletes(_ f: MutationFixture) throws -> [(draft: DraftID, gmailDraftID: GmailDraftID?)] {
        try f.ops([.pending]).compactMap {
            if case let .deleteDraft(draft, gmail) = $0.payload { return (draft, gmail) }
            return nil
        }
    }

    private func messageCount(_ f: MutationFixture, _ id: String) throws -> Int {
        try f.raw("SELECT count(*) AS n FROM messages WHERE gmail_message_id = ?", [id]).first?["n"] ?? 0
    }

    @Test func deleteInDraftsDiscardsADraftOnlyConversationAndItLeavesDraftsAtOnce() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        let message = try gmailMessageID(f, id)
        try f.upsert([draftMessage(message, thread: "td")])
        #expect(try f.view(.drafts) == ["td"])

        let discarded = try f.store.discardDrafts(in: [try f.ref("td")])
        #expect(discarded == [id])
        #expect(try f.draftRow(id)["state"] as String == "discarded")
        let queued = try deletes(f)
        #expect(queued.count == 1 && queued[0].draft == id && queued[0].gmailDraftID != nil)
        #expect(try f.ops([.pending]).allSatisfy { $0.kind == .deleteDraft })
        #expect(try messageCount(f, message) == 0)
        #expect(try f.view(.drafts).isEmpty)
        #expect(try f.store.thread(account: f.account, gmailThreadID: GmailThreadID("td")) == nil)

        try f.upsert([draftMessage(message, thread: "td")])
        #expect(try messageCount(f, message) == 0, "a refresh or backfill can't write the deleted draft back")
    }

    @Test func deleteInDraftsDiscardsEveryDraftOfAReplyAndLeavesItsMessagesAlone() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let reply = try f.syncedDraft(replyTo: "m1")
        let replyMessage = try gmailMessageID(f, reply)
        try f.upsert([draftMessage(replyMessage, thread: "t1", minutes: 20),
                      draftMessage("elsewhere", thread: "t1", minutes: 30)])
        #expect(try f.view(.drafts) == ["t1"])

        try f.store.discardDrafts(in: refs)
        let queued = try deletes(f)
        #expect(queued.count == 2, "one delete per draft")
        #expect(queued.contains { $0.draft == reply && $0.gmailDraftID != nil })
        let standIn = try #require(queued.first { $0.draft != reply })
        #expect(standIn.gmailDraftID == nil)
        #expect(try f.draftRow(standIn.draft)["gmail_message_id"] as String? == "elsewhere")
        #expect(try f.draftRow(standIn.draft)["state"] as String == "discarded")
        #expect(try !f.ops([.pending]).contains { $0.kind == .trash || $0.kind == .modifyLabels })
        #expect(try messageCount(f, replyMessage) == 0 && messageCount(f, "elsewhere") == 0)
        #expect(try f.effective("m1") == ["INBOX", "UNREAD"])
        #expect(try f.view(.drafts).isEmpty)
        #expect(try f.inbox() == ["t1"])
    }

    @Test func aDraftBeingSentKeepsItsMessage() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        let message = try gmailMessageID(f, id)
        try f.upsert([draftMessage(message, thread: "td")])
        _ = try f.store.send(id, undoWindow: .zero, origin: .app)
        try f.store.discardDrafts(in: [try f.ref("td")])
        #expect(try f.draftRow(id)["state"] as String == "sending")
        #expect(try messageCount(f, message) == 1)
        #expect(try deletes(f).isEmpty)
    }

    @Test func discardingADraftRemovesItsSyncedMessage() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        let message = try gmailMessageID(f, id)
        try f.upsert([draftMessage(message, thread: "td")])
        _ = try f.store.discardDraft(id)
        #expect(try messageCount(f, message) == 0)
        #expect(try f.view(.drafts).isEmpty)
    }

    @Test func unthreadedDraftsAreLinkedOnceThroughTheirSyncedMessage() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        let message = try gmailMessageID(f, id)
        try f.upsert([draftMessage(message, thread: "td")])
        try f.store.write { db in
            try db.execute(sql: "UPDATE drafts SET tid = NULL, gmail_thread_id = NULL WHERE draft_uuid = ?",
                           arguments: [id.rawValue])
        }
        #expect(try f.store.draft(id)?.thread == nil)
        let touched = try f.store.write { db in try DraftMessages.relinkUnthreaded(in: db) }
        #expect(touched == [try f.ref("td").rowID.rawValue])
        #expect(try f.store.draft(id)?.thread?.gmailThreadID.rawValue == "td")
        #expect(try f.store.write { db in try DraftMessages.relinkUnthreaded(in: db) }.isEmpty)
    }

    @Test func aCleanDraftDeletedElsewhereIsDiscardedAndAnEditedOneIsUploadedAgain() throws {
        let f = try MutationFixture()
        let clean = try f.syncedDraft()
        let op = try f.store.saveDraftRemotely(clean)
        _ = try f.claim()
        try f.store.fail(op, code: MailStore.deletedElsewhere, message: "the draft was deleted elsewhere", retryAt: nil)
        #expect(try f.op(op).status == .cancelled)
        #expect(try f.draftRow(clean)["state"] as String == "discarded")

        let edited = try f.syncedDraft()
        let again = try f.store.saveDraftRemotely(edited)
        _ = try f.claim()
        _ = try f.store.updateDraft(edited, content: MutationFixture.content("Edited meanwhile"), expectedVersion: nil)
        try f.store.fail(again, code: MailStore.deletedElsewhere, message: "the draft was deleted elsewhere", retryAt: nil)
        let row = try f.draftRow(edited)
        #expect(row["state"] as String == "editing")
        #expect(row["gmail_draft_id"] as String? == nil)
        #expect(try f.ops([.pending]).contains {
            if case let .upsertDraft(draft, _) = $0.payload { return draft == edited }
            return false
        })
    }
}
