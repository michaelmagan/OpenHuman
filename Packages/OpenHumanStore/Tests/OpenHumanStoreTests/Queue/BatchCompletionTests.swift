import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Synchronization
import Testing
@testable import OpenHumanStore

/// Counts committed write transactions that changed at least one row.
private final class WriteCommitCounter: TransactionObserver, @unchecked Sendable {
    private let state = Mutex((changed: false, commits: 0))

    var commits: Int { state.withLock { $0.commits } }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange() { state.withLock { $0.changed = true } }
    func databaseDidChange(with event: DatabaseEvent) { state.withLock { $0.changed = true } }
    func databaseDidCommit(_ db: Database) {
        state.withLock { s in
            if s.changed { s.commits += 1 }
            s.changed = false
        }
    }
    func databaseDidRollback(_ db: Database) { state.withLock { $0.changed = false } }
}

/// The same queue in two stores: three archives that share a coalescing key, a star on one of the archived threads,
/// and an archive that depends on the first one.
private struct QueueScene {
    let f: MarkDoneFixture
    let refs: [ThreadRef]
    let batch: [OperationID]
    let dependent: OperationID

    init() throws {
        f = try MarkDoneFixture()
        refs = try f.seed(4)
        var ids: [OperationID] = []
        for ref in refs.prefix(3) { ids += try f.store.apply(.archive([ref]), origin: .app).operationIDs }
        ids += try f.store.apply(.star([refs[0]]), origin: .app).operationIDs
        let dependent = try #require(try f.store.apply(.archive([refs[3]]), origin: .app).operationIDs.first)
        try f.store.write { db in
            try db.execute(sql: "UPDATE pending_operations SET depends_on = ? WHERE op_id = ?",
                           arguments: [ids[0].rawValue, dependent.rawValue])
        }
        _ = try f.store.claimReadyOperations(account: f.account, now: Date(), limit: 3, ownerID: "drainer")
        batch = ids
        self.dependent = dependent
    }

    func counted(_ body: (MailStore) throws -> Void) throws -> Int {
        let counter = WriteCommitCounter()
        try f.store.writer.writeWithoutTransaction { db in db.add(transactionObserver: counter, extent: .observerLifetime) }
        try body(f.store)
        return withExtendedLifetime(counter) { counter.commits }
    }

    /// Everything a completion writes, without timestamps.
    func state() throws -> [String] {
        try f.store.read { db in
            let ops = try Row.fetchAll(db, sql: """
                SELECT op_id, status, attempts, depends_on, claimed_by, last_error_code FROM pending_operations ORDER BY op_id
                """)
            let links = try Row.fetchAll(db, sql: "SELECT op_id, mid FROM pending_op_messages ORDER BY op_id, mid")
            let messages = try Row.fetchAll(db, sql: """
                SELECT mid, label_ids, server_label_ids, is_unread, is_starred, in_trash FROM messages ORDER BY mid
                """)
            let threads = try Row.fetchAll(db, sql: """
                SELECT tid, message_count, unread_count, is_starred, in_inbox, is_trashed, user_label_rids
                FROM threads ORDER BY tid
                """)
            return (ops + links + messages + threads).map(\.description)
        }
    }

    func pending() throws -> [Bool] {
        try refs.map { try #require(try f.store.thread($0)).hasPendingChanges }
    }
}

@Suite struct BatchCompletionTests {
    @Test func aBatchIsOneTransactionAndEndsInTheSameStateAsOneCompletionPerOperation() throws {
        let oneByOne = try QueueScene()
        let together = try QueueScene()
        #expect(try oneByOne.state() == together.state())

        let separateCommits = try oneByOne.counted { store in
            for id in oneByOne.batch { try store.complete(id, outcome: .labelsApplied) }
        }
        var errors: [OperationID: any Error] = [:]
        let batchCommits = try together.counted { store in
            errors = store.completeOperations(together.batch, outcome: .labelsApplied)
        }

        #expect(errors.isEmpty)
        #expect(separateCommits == together.batch.count)
        #expect(batchCommits == 1)
        #expect(try oneByOne.state() == together.state())
        #expect(try oneByOne.pending() == together.pending())
        #expect(try together.f.inbox() == [])
        for id in together.batch { #expect(try together.f.op(id).status == .succeeded) }

        let ready = try together.f.store.claimReadyOperations(account: together.f.account, now: Date(), limit: 10,
                                                              ownerID: "drainer")
        #expect(ready.map(\.id) == [together.dependent], "the dependent op is ready once the op it waits on succeeded")
    }

    @Test func returnedMessagesFoldTheSameWayInABatch() throws {
        let oneByOne = try QueueScene()
        let together = try QueueScene()
        let returned = MessageUpsert.fixture("m2", thread: "t2", minutes: 2, labels: ["UNREAD", "Label_9"], history: 5)
        let archives = Array(oneByOne.batch.prefix(3))
        for id in archives { try oneByOne.f.store.complete(id, outcome: .messagesReturned([returned])) }
        let errors = together.f.store.completeOperations(Array(together.batch.prefix(3)), outcome: .messagesReturned([returned]))
        #expect(errors.isEmpty)
        #expect(try oneByOne.state() == together.state())
    }

    @Test func anOperationThatCannotCompleteFailsAloneAndTheRestCommitTogether() throws {
        let scene = try QueueScene()
        let done = scene.batch[1]
        try scene.f.store.complete(done, outcome: .labelsApplied)
        let missing = OperationID(rawValue: 9_999)
        let ids = [scene.batch[0], done, missing, scene.batch[2]]

        var errors: [OperationID: any Error] = [:]
        let commits = try scene.counted { store in errors = store.completeOperations(ids, outcome: .labelsApplied) }

        #expect(commits == 1)
        #expect(Set(errors.keys) == [done, missing])
        #expect(errors[missing] as? StoreError == .notFound("operation 9999"))
        guard case .conflict? = errors[done] as? StoreError else {
            Issue.record("a finished op reports a conflict, got \(String(describing: errors[done]))")
            return
        }
        #expect(try scene.f.op(scene.batch[0]).status == .succeeded)
        #expect(try scene.f.op(scene.batch[2]).status == .succeeded)
        #expect(try scene.f.inbox() == [])
    }

    @Test func anOutcomeThatWritesOutsideTheQueueKeepsOneTransactionPerOperation() throws {
        let scene = try QueueScene()
        let mismatched = Array(scene.batch.prefix(2))
        let errors = scene.f.store.completeOperations(mismatched, outcome: .draftDeleted)
        #expect(Set(errors.keys) == Set(mismatched))
        for id in mismatched { #expect(try scene.f.op(id).status == .inFlight) }
    }
}
