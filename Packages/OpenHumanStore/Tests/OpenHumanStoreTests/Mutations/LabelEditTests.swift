import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct LabelEditTests {
    private func fixture() throws -> MutationFixture {
        let f = try MutationFixture()
        try f.labels([("Label_1", "Clients/Acme"), ("Label_2", "Clients/Beta"), ("Label_3", "OpenHuman/Muted")])
        try f.upsert([.fixture("m1", thread: "t1", minutes: 1, labels: ["INBOX", "Label_1"]),
                      .fixture("m2", thread: "t2", minutes: 2, labels: ["INBOX", "Label_1", "Label_2"]),
                      .fixture("m3", thread: "t3", minutes: 3, labels: ["INBOX"])])
        return f
    }

    private func name(_ f: MutationFixture, _ key: String) throws -> String? {
        try f.store.label(account: f.account, key: key)?.name
    }

    @Test func renameUpdatesTheLocalNameAtOnceAndQueuesOneOperation() throws {
        let f = try fixture()
        let receipt = try f.store.apply(.renameLabel(f.account, labelID: GmailLabelID("Label_1"), to: " Clients/Acme Corp "),
                                        origin: .app)
        #expect(try name(f, "Label_1") == "Clients/Acme Corp")
        #expect(try f.store.label(account: f.account, key: "Label_1")?.displayName == "Acme Corp")
        let op = try f.op(try #require(receipt.operationIDs.first))
        #expect(op.kind == .renameLabel && op.payload == .renameLabel(labelID: GmailLabelID("Label_1"), name: "Clients/Acme Corp"))
        #expect(receipt.undo == .renameLabel(f.account, labelID: GmailLabelID("Label_1"), to: "Clients/Acme"))
        try f.drain()
        #expect(try name(f, "Label_1") == "Clients/Acme Corp")
        #expect(try f.effective("m1").contains("Label_1"))
    }

    @Test func renameUndoRenamesBackAndSecondEditWaitsForTheFirst() throws {
        let f = try fixture()
        let first = try f.store.apply(.renameLabel(f.account, labelID: GmailLabelID("Label_1"), to: "Clients/New"), origin: .app)
        let undone = try #require(try f.store.undo(first, origin: .app))
        #expect(try name(f, "Label_1") == "Clients/Acme")
        let ops = try f.ops()
        #expect(ops.count == 2 && ops[1].dependsOn == ops[0].id)
        #expect(ops[1].payload == .renameLabel(labelID: GmailLabelID("Label_1"), name: "Clients/Acme"))
        #expect(undone.undo == .renameLabel(f.account, labelID: GmailLabelID("Label_1"), to: "Clients/New"))
        try f.drain()
        #expect(try name(f, "Label_1") == "Clients/Acme", "the first answer does not overwrite the newer name")
    }

    @Test func renameRefusesClashesEmptyReservedSystemAndAppLabels() throws {
        let f = try fixture()
        func rename(_ key: String, _ to: String) throws -> ActionReceipt {
            try f.store.apply(.renameLabel(f.account, labelID: GmailLabelID(key), to: to), origin: .app)
        }
        #expect(throws: StoreError.conflict("a label named clients/beta exists")) { _ = try rename("Label_1", "clients/beta") }
        #expect(throws: StoreError.conflict("label name is empty")) { _ = try rename("Label_1", "  ") }
        #expect(throws: StoreError.reservedLabel("OpenHuman/Other")) { _ = try rename("Label_1", "OpenHuman/Other") }
        #expect(throws: StoreError.reservedLabel("OpenHuman/Muted")) { _ = try rename("Label_3", "Muted") }
        #expect(throws: StoreError.conflict("only your own labels can be edited")) { _ = try rename("INBOX", "Elsewhere") }
        #expect(throws: StoreError.conflict("only your own labels can be edited")) { _ = try rename("CATEGORY_SOCIAL", "Elsewhere") }
        #expect(throws: StoreError.notFound("label Label_99")) { _ = try rename("Label_99", "Elsewhere") }
        #expect(try rename("Label_1", "Clients/Acme").operationIDs.isEmpty, "the same name changes nothing")
        #expect(try f.ops().isEmpty)
    }

    @Test func deleteRemovesTheLabelFromTheListAndEveryConversationAtOnce() throws {
        let f = try fixture()
        let before = try f.store.label(account: f.account, key: "Label_1")
        #expect(before?.totalThreads == 2)
        let receipt = try f.store.apply(.deleteLabel(f.account, labelID: GmailLabelID("Label_1")), origin: .app)
        #expect(receipt.undo == nil && receipt.exactUndo == nil && receipt.operationIDs.count == 1)
        #expect(try name(f, "Label_1") == nil)
        #expect(try f.store.labels(account: f.account).contains { $0.key == "Label_1" } == false)
        #expect(try f.store.labels(account: f.account).contains { $0.key == "Label_2" })
        #expect(try f.inbox().sorted() == ["t1", "t2", "t3"], "conversations keep their other labels")
        let op = try f.op(receipt.operationIDs[0])
        #expect(op.kind == .deleteLabel && op.payload == .deleteLabel(labelID: GmailLabelID("Label_1")))
        #expect(try f.store.undo(receipt, origin: .app) == nil)
        try f.drain()
        #expect(try name(f, "Label_1") == nil)
    }

    @Test func deleteRefusesSystemAndAppLabelsAndCompletionIsRepeatable() throws {
        let f = try fixture()
        for key in ["INBOX", "STARRED", "CATEGORY_PROMOTIONS"] {
            #expect(throws: StoreError.conflict("only your own labels can be edited")) {
                _ = try f.store.apply(.deleteLabel(f.account, labelID: GmailLabelID(key)), origin: .app)
            }
        }
        #expect(throws: StoreError.reservedLabel("OpenHuman/Muted")) {
            _ = try f.store.apply(.deleteLabel(f.account, labelID: GmailLabelID("Label_3")), origin: .app)
        }
        #expect(try f.ops().isEmpty)
        let receipt = try f.store.apply(.deleteLabel(f.account, labelID: GmailLabelID("Label_2")), origin: .app)
        // A sync that read Gmail before the delete may bring the label back; the completion removes it again
        try f.labels([("Label_2", "Clients/Beta")])
        #expect(try name(f, "Label_2") == "Clients/Beta")
        try f.drain()
        #expect(try name(f, "Label_2") == nil)
        #expect(try f.op(receipt.operationIDs[0]).status == .succeeded)
    }

    @Test func labelOperationsHavePerLabelOrder() throws {
        let f = try fixture()
        let rename = try f.store.apply(.renameLabel(f.account, labelID: GmailLabelID("Label_1"), to: "Clients/X"), origin: .app)
        let delete = try f.store.apply(.deleteLabel(f.account, labelID: GmailLabelID("Label_1")), origin: .app)
        #expect(try f.op(delete.operationIDs[0]).dependsOn == rename.operationIDs[0])
        let claimed = try f.claim()
        #expect(claimed.map(\.id) == [rename.operationIDs[0]], "the delete waits for the rename")
    }
}
