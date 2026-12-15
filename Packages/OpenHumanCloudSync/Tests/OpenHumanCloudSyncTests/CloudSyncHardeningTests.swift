import Foundation
import OpenHumanCloudSyncTesting
import OpenHumanCore
import Synchronization
import Testing
@testable import OpenHumanCloudSync

@Suite("Cloud sync hardening and hot paths")
struct CloudSyncHardeningTests {
    @Test func hlcHandlesNegativeAndNonFiniteClocksWithoutCrashing() {
        let negative = HLC(millis: -42, counter: 3, device: "dev")
        #expect(negative.description == "000000000000.00000003.dev")
        #expect(HLCClock.millis(Date(timeIntervalSince1970: -500)) == 0)
        #expect(HLCClock.millis(.distantPast) == 0)
        #expect(HLCClock.millis(Date(timeIntervalSince1970: .nan)) == 0)
        #expect(HLCClock.millis(Date(timeIntervalSince1970: .infinity)) == 0)

        let zero = HLC(millis: 0, counter: 0, device: "a")
        #expect(zero.description == "000000000000.00000000.a")
        #expect(HLC(zero.description) == zero)

        let maxTwelve = HLC(millis: 0xFFFF_FFFF_FFFF, counter: 0xDEAD_BEEF, device: "node-1")
        #expect(maxTwelve.description == "ffffffffffff.deadbeef.node-1")
        #expect(HLC(maxTwelve.description) == maxTwelve)

        let overTwelve = HLC(millis: 0x1_0000_0000_0000, counter: 1, device: "big")
        #expect(overTwelve.description == "1000000000000.00000001.big")
        #expect(HLC(overTwelve.description) == overTwelve)
    }

    @Test func canonicalHexAndDocumentVersionAndEstimatedBytesMatchExactValues() {
        let bytes: [UInt8] = [0x00, 0x0A, 0x7F, 0xFE, 0xFF]
        #expect(CloudCanonical.hex(bytes) == "000a7ffeff")

        let empty = CloudDocument()
        #expect(empty.version == nil)

        let t1 = HLC(millis: 10, counter: 0, device: "a")
        let t2 = HLC(millis: 20, counter: 1, device: "b")
        let t3 = HLC(millis: 30, counter: 0, device: "a")
        let doc = CloudDocument(fields: ["x": CloudField(value: 1, hlc: t1), "y": CloudField(value: 2, hlc: t2)],
                                deletedAt: t3)
        #expect(doc.version == t3)
        let revived = CloudDocument(fields: ["x": CloudField(value: 1, hlc: t3)], deletedAt: t1)
        #expect(revived.version == t3)

        let record = CloudRecord(id: recordID("split.size"), type: "Split", format: 1, keyID: "k1", hlc: t2,
                                 device: "dev-1", deleted: false, payload: .inline(Data(repeating: 1, count: 100)))
        let expectedBytes = 100 + workZone.name.utf8.count + "split.size".utf8.count + "Split".utf8.count
            + "k1".utf8.count + t2.description.utf8.count + "dev-1".utf8.count + 256
        #expect(record.estimatedBytes == expectedBytes)
    }

    @Test func sidecarReusesPreparedStatementsAndSupportsLightweightQueries() throws {
        let sidecar = try CloudSyncSidecar(location: .inMemory)
        try sidecar.transaction {
            for index in 0..<50 {
                let id = recordID("split.\(index)")
                let stamp = HLC(millis: 1_000 + Int64(index), counter: 0, device: "d1")
                let doc = CloudDocument(fields: ["name": CloudField(value: .string("Item \(index)"), hlc: stamp)])
                try sidecar.putDocument(id, type: "Split", doc)
                try sidecar.putMirror(id, MirrorRow(type: "Split", hlc: stamp, device: "d1", deleted: false, keyID: "k1",
                                                    systemFields: Data("tag-\(index)".utf8), digest: Data([1, 2, 3])))
                try sidecar.putOutbox(OutboxRow(id: id, hlc: stamp, operation: .save,
                                                state: index % 2 == 0 ? .waiting : .blocked, forceAsset: false))
                if index < 10 {
                    try sidecar.putParked(ParkedRow(id: id, reason: index == 0 ? .apply : .key, record: nil))
                }
            }
        }

        #expect(try sidecar.parkedCount() == 10)
        #expect(try sidecar.parkedReason(recordID("split.0")) == .apply)
        #expect(try sidecar.parkedReason(recordID("split.1")) == .key)
        #expect(try sidecar.parkedReason(recordID("split.49")) == nil)
        #expect(try sidecar.mirrorSystemFields(recordID("split.7")) == Data("tag-7".utf8))

        let versions = try sidecar.documentVersions(in: workZone)
        #expect(versions.count == 50)
        #expect(try sidecar.outboxRows(state: .waiting).count == 25)
        let requeued = try sidecar.requeueOutbox(from: .waiting)
        #expect(requeued.count == 25)
        #expect(try sidecar.outboxRows(state: .ready).count == 25)
        #expect(try sidecar.outboxRows(state: .blocked).count == 25)

        for index in 0..<15 {
            try sidecar.appendLog(CloudDiagnostic(date: Date(timeIntervalSince1970: Double(index)), kind: .started,
                                                  code: nil, count: 1), keep: 5)
        }
        #expect(try sidecar.log(limit: 20).count == 5)
        #expect(sidecar.cachedStatementCount > 0 && sidecar.cachedStatementCount <= 25)
    }

    @Test func nestedSidecarTransactionRollsBackOnlyInnerWrites() throws {
        struct Boom: Error {}
        let sidecar = try CloudSyncSidecar(location: .inMemory)
        let keptID = recordID("split.kept")
        let rolledBackID = recordID("split.rolledback")
        let stamp = HLC(millis: 2_000, counter: 0, device: "d1")
        let doc = CloudDocument(fields: ["name": CloudField(value: .string("ok"), hlc: stamp)])

        try sidecar.transaction {
            try sidecar.putDocument(keptID, type: "Split", doc)
            do {
                try sidecar.transaction {
                    try sidecar.putDocument(rolledBackID, type: "Split", doc)
                    throw Boom()
                }
            } catch is Boom {}
        }

        #expect(try sidecar.document(keptID)?.document == doc)
        #expect(try sidecar.document(rolledBackID) == nil)
    }

    @Test func expiredTombstoneDeletesSplitOnLimitExceededAndComplete() async throws {
        let pair = try await Pair()
        for index in 0..<10 {
            try await pair.a.edit(recordID("split.\(index)"), ["name": .string("Item \(index)")])
        }
        await pair.share()
        pair.later()
        for index in 0..<10 {
            try await pair.a.edit(recordID("split.\(index)"), nil)
        }
        await pair.a.sync.sync()
        #expect(pair.account.records(in: workZone).count == 10)

        pair.clock.advance(by: .seconds(91 * 86_400))
        pair.account.setLimits(FakeCloudAccount.Limits(maxRecordsPerRequest: 3))
        await pair.a.sync.stop()
        await pair.a.sync.start()
        await pair.a.sync.sync()

        #expect(pair.account.records(in: workZone).isEmpty)
        #expect(await pair.a.sync.pendingUploadCount() == 0)
        #expect(await pair.a.sync.diagnostics().contains { $0.kind == .batchSplit })
    }

    @Test func mixedSaveAndDeleteLimitExceededSplitsInsteadOfForcingAsset() async throws {
        let pair = try await Pair()
        let doomed = recordID("split.doomed")
        try await pair.a.edit(doomed, ["name": "Old"])
        await pair.share()
        pair.later()
        try await pair.a.edit(doomed, nil)
        await pair.a.sync.sync()

        pair.clock.advance(by: .seconds(91 * 86_400))
        await pair.a.sync.stop()
        await pair.a.sync.start()
        let fresh = recordID("split.fresh")
        try await pair.a.edit(fresh, ["name": "Fresh"])
        pair.account.setLimits(FakeCloudAccount.Limits(maxRecordsPerRequest: 1))
        await pair.a.sync.send()

        #expect(pair.account.record(doomed) == nil)
        let saved = try #require(pair.account.record(fresh))
        guard case .inline = saved.payload else {
            Issue.record("expected inline payload rather than forced asset on mixed batch split")
            return
        }
        #expect(await pair.a.sync.pendingUploadCount() == 0)
    }

    @Test func batchLevelLimitExceededConvergesFromDefaultBatchLimit() async throws {
        let clock = TestClock()
        let keychain = FakeSyncedKeychain()
        let saved = AtomicCounter()
        let local = InMemoryCloudLocal()
        let config = CloudSync.Configuration(deviceID: "device-a", types: registeredTypes,
                                             limits: CloudLimits(maxRecordsPerBatch: 250))
        let sync = try CloudSync(store: .inMemory, configuration: config, keys: keychain.store(for: "A"), local: local,
                                 clock: clock, makeKey: { testKey("key-a") }, database: { _, delegate in
                                     BatchLimitCloudDatabase(delegate: delegate, maxAcceptedBatch: 4, saved: saved)
                                 })
        await sync.start()
        for index in 0..<20 {
            try await sync.recordLocalChange(recordID("split.\(index)"), type: "Split",
                                             values: ["name": .string("S\(index)")])
        }
        await sync.send()

        #expect(await sync.pendingUploadCount() == 0)
        #expect(saved.value == 20)
        // 250 -> 125 -> 62 -> 31 -> 15 -> 7 -> 3 (6 splits, exceeds the old 3-iteration cap)
        #expect(await sync.diagnostics().filter { $0.kind == .batchSplit }.count >= 5)
    }

    @Test func multiRecordFetchAndDeleteBatchConvergesDeterministically() async throws {
        let pair = try await Pair()
        for index in 0..<30 {
            try await pair.a.edit(recordID("split.\(index)"), ["name": .string("Name \(index)")])
        }
        await pair.share()

        for index in 0..<30 {
            #expect(await pair.b.local.values(recordID("split.\(index)")) == ["name": .string("Name \(index)")])
        }
        #expect(await pair.b.sync.pendingUploadCount() == 0)
        #expect(await pair.b.sync.waitingRecordCount() == 0)
    }
}

private final class AtomicCounter: Sendable {
    private let count = Mutex(0)

    func add(_ delta: Int) { count.withLock { $0 += delta } }
    var value: Int { count.withLock { $0 } }
}

private actor BatchLimitCloudDatabase: CloudDatabase {
    let maxAcceptedBatch: Int
    private weak var delegate: (any CloudDatabaseDelegate)?
    private let saved: AtomicCounter
    private var pending: [CloudPendingChange] = []

    init(delegate: any CloudDatabaseDelegate, maxAcceptedBatch: Int, saved: AtomicCounter) {
        self.delegate = delegate
        self.maxAcceptedBatch = maxAcceptedBatch
        self.saved = saved
    }

    func addZoneChanges(_ changes: [CloudPendingZoneChange]) async {}

    func addRecordChanges(_ changes: [CloudPendingChange]) async {
        for change in changes where !pending.contains(change) { pending.append(change) }
    }

    func fetchChanges() async throws {}

    func sendChanges() async throws {
        while !pending.isEmpty {
            guard let delegate, let batch = await delegate.nextBatch(for: pending) else { break }
            if batch.saves.count + batch.deletes.count > maxAcceptedBatch {
                throw CloudError.limitExceeded
            }
            let sent = Set(batch.saves.map { CloudPendingChange.saveRecord($0.id) })
            pending.removeAll { sent.contains($0) || batch.discarded.contains($0) }
            saved.add(batch.saves.count)
            await delegate.handle(.recordsSent(saved: batch.saves, deleted: [], failedSaves: [], failedDeletes: []))
        }
    }

    func accountStatus() async throws -> CloudAccountStatus { .available }
    func cancel() async {}
}
