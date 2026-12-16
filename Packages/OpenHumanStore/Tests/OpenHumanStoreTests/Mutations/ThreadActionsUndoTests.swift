import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct ThreadActionsUndoTests {
    private func edit(_ f: MutationFixture, _ ids: [String], add: [String], remove: [String]) -> MessageLabelEdit {
        MessageLabelEdit(account: f.account, ids: ids.map { GmailMessageID($0) }, add: add.map { GmailLabelID($0) },
                         remove: remove.map { GmailLabelID($0) })
    }

    private func messageIDs(_ f: MutationFixture, _ receipt: ActionReceipt) throws -> Set<String> {
        var out = Set<String>()
        for id in receipt.operationIDs {
            switch try f.op(id).payload {
            case let .trash(ids), let .untrash(ids): out.formUnion(ids.map(\.rawValue))
            case let .modifyLabels(ids, _, _, _): out.formUnion(ids.map(\.rawValue))
            default: break
            }
        }
        return out
    }

    @Test(arguments: [false, true]) func undoOfATrashRestoresOnlyWhatTheTrashMoved(drained: Bool) throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("a", thread: "t1", minutes: 1, labels: ["INBOX"]),
                      .fixture("b", thread: "t1", minutes: 2, labels: ["IMPORTANT"]),
                      .fixture("c", thread: "t1", minutes: 3, labels: ["TRASH"]),
                      .fixture("d", thread: "t1", minutes: 4, labels: ["SPAM"])])
        let t1 = try f.ref("t1")
        let receipt = try f.store.apply(.trash([t1]), origin: .app)
        #expect(receipt.undo == .untrash([t1]))
        #expect(receipt.exactUndo == .modifyMessages([edit(f, ["a"], add: ["INBOX"], remove: ["TRASH"]),
                                                      edit(f, ["b"], add: [], remove: ["TRASH"]),
                                                      edit(f, ["d"], add: ["SPAM"], remove: ["TRASH"])]))
        let trashOp = try #require(receipt.operationIDs.first)
        if drained {
            try f.drain()
            #expect(try f.server("a") == ["TRASH"] && f.server("b") == ["IMPORTANT", "TRASH"] && f.server("d") == ["TRASH"])
        } else {
            #expect(try f.claim().map(\.id) == [trashOp])
        }

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        #expect(try messageIDs(f, undone) == ["a", "b", "d"])
        #expect(try f.effective("a") == ["INBOX"] && f.effective("b") == ["IMPORTANT"])
        #expect(try f.effective("c") == ["TRASH"] && f.effective("d") == ["SPAM"])
        if !drained { try f.store.complete(trashOp, outcome: .labelsApplied) }
        try f.drain()
        #expect(try f.server("a") == ["INBOX"] && f.server("b") == ["IMPORTANT"])
        #expect(try f.server("c") == ["TRASH"] && f.server("d") == ["SPAM"])
        #expect(try f.inbox() == ["t1"])

        let redone = try #require(try f.store.undo(undone, origin: .app))
        #expect(try messageIDs(f, redone) == ["a", "b", "d"])
        #expect(try f.effective("a") == ["TRASH"] && f.effective("b") == ["IMPORTANT", "TRASH"])
        #expect(try f.effective("c") == ["TRASH"] && f.effective("d") == ["TRASH"] && f.inbox().isEmpty)
    }

    @Test func undoOfAnUntrashPutsBackOnlyTheMessagesItTookOutOfTrash() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("a", thread: "t1", minutes: 1, labels: ["INBOX"]),
                      .fixture("b", thread: "t1", minutes: 2, labels: ["TRASH"])])
        let t1 = try f.ref("t1")
        let receipt = try f.store.apply(.untrash([t1]), origin: .app)
        #expect(receipt.exactUndo == .modifyMessages([edit(f, ["b"], add: ["TRASH"], remove: ["INBOX"])]))
        try f.drain()
        #expect(try f.server("b") == ["INBOX"])

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        #expect(try undone.operationIDs.map { try f.op($0).payload } == [.trash(ids: [GmailMessageID("b")])])
        try f.drain()
        #expect(try f.server("a") == ["INBOX"] && f.server("b") == ["TRASH"])
    }

    @Test func undoOfASpamRestoresInboxOnlyWhereItWas() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("a", thread: "t1", minutes: 1, labels: ["INBOX"]),
                      .fixture("b", thread: "t1", minutes: 2, labels: [])])
        let t1 = try f.ref("t1")
        let receipt = try f.store.apply(.markSpam([t1]), origin: .app)
        #expect(receipt.undo == .markNotSpam([t1]))
        #expect(receipt.exactUndo == .modifyMessages([edit(f, ["a"], add: ["INBOX"], remove: ["SPAM"]),
                                                      edit(f, ["b"], add: [], remove: ["SPAM"])]))
        try f.drain()

        let undone = try #require(try f.store.undo(receipt, origin: .app))
        #expect(try f.effective("a") == ["INBOX"] && f.effective("b").isEmpty)
        try f.drain()
        #expect(try f.server("a") == ["INBOX"] && f.server("b").isEmpty)

        _ = try #require(try f.store.undo(undone, origin: .app))
        #expect(try f.effective("a") == ["SPAM"] && f.effective("b") == ["SPAM"])
    }

    @Test func messageEditsSkipUnknownAndDraftMessagesAndRefuseTrashBothWays() throws {
        let f = try MutationFixture()
        try f.upsert([.fixture("a", thread: "t1", minutes: 1, labels: ["INBOX"]),
                      .fixture("dr", thread: "t1", minutes: 2, labels: ["DRAFT"])])
        let none = try f.store.apply(.modifyMessages([edit(f, ["gone", "dr"], add: ["TRASH"], remove: [])]), origin: .app)
        #expect(none.operationIDs.isEmpty && none.undo == nil)
        #expect(try f.effective("dr") == ["DRAFT"])
        #expect(throws: StoreError.self) {
            try f.store.apply(.modifyMessages([edit(f, ["a"], add: ["TRASH"], remove: ["TRASH"])]), origin: .app)
        }
        #expect(try f.ops().isEmpty && f.effective("a") == ["INBOX"])
    }
}
