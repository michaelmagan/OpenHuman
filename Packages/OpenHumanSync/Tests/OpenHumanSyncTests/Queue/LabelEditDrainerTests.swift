import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct LabelEditDrainerTests {
    private func harness(label name: String = "Clients/Acme") async throws -> (WriteHarness, String) {
        let h = try await WriteHarness(threads: 2)
        let id = await h.gmail.addUserLabel(name)
        await h.gmail.modifyLabels(messageID: try #require(await h.gmail.messageIDs(inThread: h.threads[0]).first), add: [id])
        try h.store.upsertLabels(try await h.gmail.listLabels().map(GmailMapper.labelUpsert), account: h.account,
                                 removeMissing: false)
        return (h, id)
    }

    @Test func aRenameReachesGmailAndKeepsTheLocalName() async throws {
        let (h, id) = try await harness()
        let receipt = try h.store.apply(.renameLabel(h.account, labelID: GmailLabelID(id), to: "Clients/Acme Corp"), origin: .app)
        #expect(try h.store.label(account: h.account, key: id)?.name == "Clients/Acme Corp")
        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.succeeded == 1 && report.failed == 0)
        #expect(try await h.gmail.getLabel(id: id).name == "Clients/Acme Corp")
        #expect(try h.store.label(account: h.account, key: id)?.name == "Clients/Acme Corp")
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .succeeded)
        #expect(await h.gmail.callCount(.patchLabel) == 1)
    }

    @Test func aRenameUndoneBeforeItSyncsEndsWithTheOriginalNameInGmail() async throws {
        let (h, id) = try await harness()
        let receipt = try h.store.apply(.renameLabel(h.account, labelID: GmailLabelID(id), to: "Clients/Other"), origin: .app)
        _ = try h.store.undo(receipt, origin: .app)
        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.succeeded == 2)
        #expect(try await h.gmail.getLabel(id: id).name == "Clients/Acme")
        #expect(try h.store.label(account: h.account, key: id)?.name == "Clients/Acme")
    }

    @Test func aDeleteRemovesTheLabelFromGmailAndThreadsKeepTheirOthers() async throws {
        let (h, id) = try await harness()
        let receipt = try h.store.apply(.deleteLabel(h.account, labelID: GmailLabelID(id)), origin: .app)
        #expect(try h.store.labels(account: h.account).contains { $0.key == id } == false)
        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.succeeded == 1)
        #expect(try await h.gmail.listLabels().contains { $0.id == id } == false)
        #expect(!(await h.serverLabels(ofThread: h.threads[0])).contains(id))
        #expect((await h.serverLabels(ofThread: h.threads[0])).contains("INBOX"))
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .succeeded)
    }

    @Test func aDeleteOfALabelAlreadyGoneIsDone() async throws {
        let (h, id) = try await harness()
        _ = try h.store.apply(.deleteLabel(h.account, labelID: GmailLabelID(id)), origin: .app)
        try await h.gmail.deleteLabel(id: id)
        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.succeeded == 1 && report.failed == 0 && report.retried == 0)
        #expect(await h.gmail.callCount(.deleteLabel) == 2)
    }

    @Test func aDeleteRetriesAfterOfflineAndBacksOffLikeOtherOps() async throws {
        let (h, id) = try await harness()
        let receipt = try h.store.apply(.deleteLabel(h.account, labelID: GmailLabelID(id)), origin: .app)
        await h.gmail.failNext(.deleteLabel, with: .transport(.notConnected))
        let drainer = h.drainer(api: h.gmail)
        #expect(await drainer.drainOnce().released >= 1)
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .pending)
        (h.clock as! InstantClock).advance(by: OperationDrainer.offlineRetry)
        #expect(await drainer.drainOnce().succeeded == 1)

        let (g, other) = try await harness(label: "Projects")
        let second = try g.store.apply(.renameLabel(g.account, labelID: GmailLabelID(other), to: "Projects 2"), origin: .app)
        await g.gmail.failNext(.patchLabel, with: .server(status: 503, message: "backend"))
        let again = await g.drainer(api: g.gmail).drainOnce()
        #expect(again.retried == 1)
        let item = try #require(try g.store.operation(second.operationIDs[0]))
        #expect(item.status == .pending && item.attempts == 1 && item.nextRetryAt > g.clock.now)
    }

    @Test func aRenameOfAMissingLabelFailsAndDoesNotRetry() async throws {
        let (h, id) = try await harness()
        let receipt = try h.store.apply(.renameLabel(h.account, labelID: GmailLabelID(id), to: "Clients/Z"), origin: .app)
        try await h.gmail.deleteLabel(id: id)
        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.failed == 1)
        #expect(try h.store.operation(receipt.operationIDs[0])?.lastErrorCode == "label_missing")
    }

    @Test func labelEditsFromTheCliOrAnAgentNeverReachGmail() async throws {
        let (h, id) = try await harness()
        for origin in [OperationOrigin.cli, .agent] {
            let receipt = try h.store.apply(.renameLabel(h.account, labelID: GmailLabelID(id), to: "Clients/\(origin.rawValue)"),
                                            origin: origin)
            _ = await h.drainer(api: h.gmail).drainOnce()
            #expect(try h.store.operation(receipt.operationIDs[0])?.lastErrorCode == "not_applied_outside_app")
        }
        #expect(await h.gmail.callCount(.patchLabel) == 0)
    }
}
