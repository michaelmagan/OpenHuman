import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

// Retry on a failed change runs it again on the messages it held when it failed, never on the conversations as they
// are at retry time
@Suite struct RetryFailedOperationTests {
    private func failed(_ f: MutationFixture, _ receipt: ActionReceipt) throws -> OperationID {
        let op = try #require(receipt.operationIDs.first)
        try f.claim()
        return try f.store.failOperation(op, code: "bad_request", message: "refused")
    }

    private func targets(_ f: MutationFixture, _ id: OperationID) throws -> [String] {
        try #require(MailStore.targetIDs(of: try f.op(id).payload)).map(\.rawValue)
    }

    @Test func aReplyThatArrivedAfterTheFailureIsLeftAlone() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        let failure = try failed(f, try f.store.apply(.archive(refs), origin: .app))
        #expect(try f.op(failure).status == .failed)
        #expect(try f.inbox().sorted() == ["t1", "t2"], "the failed archive brought both back")
        try f.upsert([.fixture("m1b", thread: "t1", minutes: 30, labels: ["INBOX", "UNREAD"])])

        let receipt = try f.store.retryFailedOperation(failure, origin: .app)
        let retried = try #require(receipt.operationIDs.first)
        #expect(receipt.operationIDs.count == 1)
        #expect(try targets(f, retried).sorted() == ["m1", "m2"])
        #expect(try f.store.operation(failure) == nil, "the failure is cleared with the retry")
        #expect(try f.effective("m1b").contains("INBOX"), "the new reply stays in the Inbox")
        let archived = try f.effective("m1").union(try f.effective("m2"))
        #expect(!archived.contains("INBOX"))
        #expect(try f.inbox() == ["t1"], "the conversation with the new reply stays")

        try f.drain()
        #expect(try f.server("m1b") == ["INBOX", "UNREAD"])
        let first = try f.server("m1")
        #expect(!first.contains("INBOX"))
    }

    @Test func aFailedMarkReadDoesNotMarkANewReplyRead() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let failure = try failed(f, try f.store.apply(.markRead(refs), origin: .app))
        try f.upsert([.fixture("m1b", thread: "t1", minutes: 30, labels: ["INBOX", "UNREAD"])])

        _ = try f.store.retryFailedOperation(failure, origin: .app)
        try f.drain()
        let read = try f.server("m1")
        #expect(!read.contains("UNREAD"))
        #expect(try f.server("m1b").contains("UNREAD"), "the reply is still unread")
    }

    // After part of a bulk trash went through, the failed row holds only the rest. The user then took one of the done
    // messages back out of Trash; Retry must not trash it again
    @Test func aPartlyDoneTrashRetriesOnlyTheMessagesThatFailed() throws {
        let f = try MutationFixture()
        let refs = try f.seed(3)
        let receipt = try f.store.apply(.trash(refs), origin: .app)
        let op = try #require(receipt.operationIDs.first)
        try f.claim()
        try f.store.recordProgress(op, done: [GmailMessageID("m1"), GmailMessageID("m2")])
        let failure = try f.store.failOperation(op, code: "bad_request", message: "refused")
        #expect(failure != op)
        #expect(try targets(f, failure) == ["m3"])
        #expect(try f.op(op).status == .succeeded)
        _ = try f.store.apply(.untrash([refs[0]]), origin: .app)
        try f.drain()
        let movedBack = try f.server("m1")
        #expect(!movedBack.contains("TRASH"))

        let retry = try f.store.retryFailedOperation(failure, origin: .app)
        let retried = try #require(retry.operationIDs.first)
        #expect(retry.operationIDs.count == 1)
        #expect(try targets(f, retried) == ["m3"])
        try f.drain()
        let after = try f.server("m1")
        #expect(!after.contains("TRASH"), "the message moved back stays out of Trash")
        #expect(try f.server("m2").contains("TRASH"))
        #expect(try f.server("m3").contains("TRASH"))
    }

    // The retry is a new change: it queues after what the user did since, so it applies last and runs last
    @Test func theRetryQueuesAfterChangesMadeSinceTheFailure() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let failure = try failed(f, try f.store.apply(.archive(refs), origin: .app))
        let since = try #require(try f.store.apply(.star(refs), origin: .app).operationIDs.first)

        let retried = try #require(try f.store.retryFailedOperation(failure, origin: .app).operationIDs.first)
        #expect(retried.rawValue > since.rawValue)
        let order = try f.drain().map(\.id)
        #expect(order == [since, retried])
        #expect(try f.server("m1") == ["STARRED", "UNREAD"])
    }

    @Test func undoTakesTheRetryBack() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let failure = try failed(f, try f.store.apply(.archive(refs), origin: .app))
        let receipt = try f.store.retryFailedOperation(failure, origin: .app)
        #expect(try f.inbox().isEmpty)
        _ = try f.store.undo(receipt, origin: .app)
        #expect(try f.inbox() == ["t1"])
        #expect(try f.ops([.pending, .inFlight]).isEmpty, "the unsent retry is cancelled")
    }

    @Test func onlyAFailedTriageChangeCanBeRetried() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        let live = try #require(try f.store.apply(.archive(refs), origin: .app).operationIDs.first)
        #expect(throws: StoreError.self) { try f.store.retryFailedOperation(live, origin: .app) }
        #expect(try f.op(live).status == .pending, "a live op is left as it was")

        let create = try f.store.apply(.createLabel(f.account, name: "Synthetic", applyTo: refs), origin: .app)
        let label = try #require(try create.operationIDs.first { try f.op($0).kind == .createLabel })
        try f.claim()
        _ = try f.store.failOperation(label, code: "bad_request", message: "refused")
        #expect(throws: StoreError.self) { try f.store.retryFailedOperation(label, origin: .app) }
        #expect(try f.op(label).status == .failed, "the failure stays for its notice")
    }

    // Undo of a trash restores the exact earlier labels. An archived message was never in the Inbox, so a retried
    // restore takes it out of Trash and leaves it archived
    @Test func aRetriedRestoreOfAnArchivedMessageStaysArchived() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["UNREAD"])])
        let trash = try f.store.apply(.trash([try f.ref("t1")]), origin: .app)
        try f.drain()
        let restore = try #require(try f.store.undo(trash, origin: .app))
        let failure = try failed(f, restore)
        #expect(try f.op(failure).kind == .untrash)

        _ = try f.store.retryFailedOperation(failure, origin: .app)
        try f.drain()
        #expect(try f.server("m1") == ["UNREAD"])
        #expect(try f.inbox().isEmpty, "the message stays archived")
        #expect(try f.ops([.failed]).isEmpty)
    }

    // Untrash moves messages back to the Inbox with a labels op that follows it. When the untrash fails that op fails
    // with it, and Retry on the untrash carries it, so the conversation comes back to the Inbox
    @Test func aRetriedUntrashReturnsToTheInbox() throws {
        let f = try MutationFixture()
        let refs = try f.seed(1)
        _ = try f.store.apply(.trash(refs), origin: .app)
        try f.drain()
        let untrash = try f.store.apply(.untrash(refs), origin: .app)
        #expect(untrash.operationIDs.count == 2)
        let failure = try failed(f, untrash)
        let follower = try f.op(untrash.operationIDs[1])
        #expect(follower.status == .failed && follower.lastErrorCode == "dependency_failed")

        let retry = try f.store.retryFailedOperation(failure, origin: .app)
        #expect(try f.store.operation(follower.id) == nil, "the follower's failure is cleared with the retry")
        try f.drain()
        let back = try f.server("m1")
        #expect(back.contains("INBOX") && !back.contains("TRASH"))
        #expect(try f.inbox() == ["t1"])
        #expect(try f.ops([.failed]).isEmpty)
        _ = try f.store.undo(retry, origin: .app)
        try f.drain()
        let undone = try f.server("m1")
        #expect(undone.contains("TRASH") && !undone.contains("INBOX"), "undo puts it back in Trash")
        #expect(try f.inbox().isEmpty, "the conversation leaves the Inbox again")
    }

    // Gmail took one message of an untrash and refused the other. The failed row holds the refused one, and the
    // Inbox step for it fails with it, so Retry brings that message back to the Inbox too
    @Test func aRetryOfASplitUntrashReturnsTheRefusedMessageToTheInbox() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        _ = try f.store.apply(.trash(refs), origin: .app)
        try f.drain()
        let untrash = try f.store.apply(.untrash(refs), origin: .app)
        let op = untrash.operationIDs[0], step = untrash.operationIDs[1]
        try f.claim()
        try f.store.recordProgress(op, done: [GmailMessageID("m1")])
        let failure = try f.store.failOperation(op, code: "bad_request", message: "refused")
        #expect(try failure != op && targets(f, failure) == ["m2"])
        #expect(try f.op(step).status == .pending && targets(f, step) == ["m1"])
        let held = try #require(try f.ops([.failed]).first { $0.dependsOn == failure })
        #expect(try held.lastErrorCode == "dependency_failed" && targets(f, held.id) == ["m2"])
        try f.drain()
        #expect(try f.server("m1").contains("INBOX"))

        _ = try f.store.retryFailedOperation(failure, origin: .app)
        try f.drain()
        let back = try f.server("m2")
        #expect(back.contains("INBOX") && !back.contains("TRASH"))
        #expect(try f.inbox().sorted() == ["t1", "t2"])
        #expect(try f.ops([.failed]).isEmpty)
    }

    // The same split for an Undo of a trash: the step restoring the earlier labels keeps the done message, and its
    // part for the refused one fails with it, so Retry restores exactly those labels
    @Test func aRetryOfASplitRestoreBringsBackTheEarlierLabels() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        let trash = try f.store.apply(.trash(refs), origin: .app)
        try f.drain()
        let restore = try #require(try f.store.undo(trash, origin: .app))
        let op = try #require(try restore.operationIDs.first { try f.op($0).kind == .untrash })
        let step = try #require(try restore.operationIDs.first { try f.op($0).kind == .modifyLabels })
        #expect(try targets(f, op).sorted() == ["m1", "m2"])
        try f.claim()
        try f.store.recordProgress(op, done: [GmailMessageID("m1")])
        let failure = try f.store.failOperation(op, code: "bad_request", message: "refused")
        #expect(try targets(f, step) == ["m1"])
        try f.drain()

        _ = try f.store.retryFailedOperation(failure, origin: .app)
        try f.drain()
        for message in ["m1", "m2"] {
            #expect(try f.server(message) == ["INBOX", "UNREAD"], "\(message) has its earlier labels")
        }
        #expect(try f.inbox().sorted() == ["t1", "t2"])
        #expect(try f.ops([.failed]).isEmpty)
    }

    // When the step after the split covers only refused messages it fails whole, as a follower of the failed row
    @Test func aStepLeftWithOnlyRefusedMessagesFailsWithThem() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["TRASH", "INBOX"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["TRASH"])])
        let edit = MessageLabelEdit(account: f.account, ids: [GmailMessageID("m1"), GmailMessageID("m2")],
                                    add: [GmailLabelID("INBOX")], remove: [GmailLabelID("TRASH")])
        let restore = try f.store.apply(.modifyMessages([edit]), origin: .app)
        let op = try #require(try restore.operationIDs.first { try f.op($0).kind == .untrash })
        let step = try #require(try restore.operationIDs.first { try f.op($0).kind == .modifyLabels })
        #expect(try targets(f, step) == ["m2"])
        try f.claim()
        try f.store.recordProgress(op, done: [GmailMessageID("m1")])
        let failure = try f.store.failOperation(op, code: "bad_request", message: "refused")
        let held = try f.op(step)
        #expect(held.status == .failed && held.lastErrorCode == "dependency_failed" && held.dependsOn == failure)

        _ = try f.store.retryFailedOperation(failure, origin: .app)
        try f.drain()
        let back = try f.server("m2")
        #expect(back.contains("INBOX") && !back.contains("TRASH"))
        #expect(try f.inbox().sorted() == ["t1", "t2"])
        #expect(try f.ops([.failed]).isEmpty)
    }

    // An exact restore can relabel a message that is not in Trash in the same step; the retry relabels it without
    // touching Trash
    @Test func aRetriedRestoreRelabelsAMessageOutsideTheUntrash() throws {
        let f = try MutationFixture()
        let refs = try f.seed(2)
        _ = try f.store.apply(.trash([refs[0]]), origin: .app)
        _ = try f.store.apply(.archive([refs[1]]), origin: .app)
        try f.drain()
        let untrash = try f.store.apply(.untrash([refs[0]]), origin: .app)
        let step = untrash.operationIDs[1]
        try f.store.write { db in
            try db.execute(sql: "UPDATE pending_operations SET payload_json = ? WHERE op_id = ?", arguments: [
                OperationPayloadCodec.encode(.modifyLabels(ids: [GmailMessageID("m1"), GmailMessageID("m2")],
                                                           add: [GmailLabelID("INBOX")], remove: [], addNames: [])),
                step.rawValue])
        }
        let failure = try failed(f, untrash)

        _ = try f.store.retryFailedOperation(failure, origin: .app)
        try f.drain()
        let back = try f.server("m1"), other = try f.server("m2")
        #expect(back.contains("INBOX") && !back.contains("TRASH"))
        #expect(other.contains("INBOX") && !other.contains("TRASH"))
        #expect(try f.ops([.failed]).isEmpty)
    }

    @Test func theFailedConversationsAreReadInOrderOnce() throws {
        let f = try MutationFixture()
        _ = try f.seed(3)
        try f.upsert([.fixture("m2b", thread: "t2", minutes: 30, labels: ["INBOX"])])
        let ids = ["m3", "m2", "unknown", "m2b", "m1"].map { GmailMessageID($0) }
        let refs = try f.store.threadRefs(account: f.account, messages: ids)
        #expect(refs.map(\.gmailThreadID.rawValue) == ["t3", "t2", "t1"])
        #expect(try f.store.threadRefs(account: f.account, messages: []).isEmpty)
    }
}
