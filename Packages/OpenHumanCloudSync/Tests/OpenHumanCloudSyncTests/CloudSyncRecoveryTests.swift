import Foundation
import OpenHumanCloudSync
import OpenHumanCloudSyncTesting
import OpenHumanCore
import Synchronization
import Testing

@Suite("Cloud sync recovers what an ended app left behind")
struct CloudSyncRecoveryTests {
    @Test func aRecordStoredButNotAppliedBeforeTheAppEndedIsAppliedAtTheNextStart() async throws {
        let clock = TestClock()
        let account = FakeCloudAccount()
        let keychain = FakeSyncedKeychain()
        let a = try TestDevice("A", account: account, keychain: keychain, clock: clock)
        let keys = keychain.store(for: "B")
        await a.sync.start()
        let split = recordID("split.after-crash")
        let values: [String: CloudValue] = ["name": "Receipts", "rule": "label:receipts"]
        try await a.edit(split, values)
        await a.sync.sync()
        keychain.deliver()

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-sync-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sync.sqlite")
        let device = FakeCloudDevice(account: account)
        let configuration = CloudSync.Configuration(deviceID: "device-b", types: registeredTypes)

        // The record is stored, then the app ends before it reaches the local side
        let ending = EndingLocal()
        let first = try CloudSync(store: .file(file), configuration: configuration, keys: keys,
                                  local: ending, clock: clock, makeKey: { testKey("key-b") }, database: device.makeDatabase)
        await first.start()
        let fetching = Task { await first.fetch() }
        await ending.reached()

        let local = InMemoryCloudLocal()
        let second = try CloudSync(store: .file(file), configuration: configuration, keys: keys,
                                   local: local, clock: clock, makeKey: { testKey("key-b") }, database: device.makeDatabase)
        await second.start()
        _ = await second.fetch()
        #expect(await local.values(split) == values)
        #expect(await second.waitingRecordCount() == 0)

        ending.release()
        _ = await fetching.value
    }

    @Test func aParkedApplyCutShortByTheAppEndingIsAppliedAtTheNextStart() async throws {
        let clock = TestClock()
        let account = FakeCloudAccount()
        let keychain = FakeSyncedKeychain()
        let a = try TestDevice("A", account: account, keychain: keychain, clock: clock)
        let keys = keychain.store(for: "B")
        await a.sync.start()
        let split = recordID("split.retried")
        let values: [String: CloudValue] = ["name": "Receipts", "rule": "label:receipts"]
        try await a.edit(split, values)
        await a.sync.sync()
        keychain.deliver()

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-sync-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sync.sqlite")
        let device = FakeCloudDevice(account: account)
        let configuration = CloudSync.Configuration(deviceID: "device-b", types: registeredTypes)
        func engine(_ local: any CloudSyncLocal) throws -> CloudSync {
            try CloudSync(store: .file(file), configuration: configuration, keys: keys, local: local, clock: clock,
                          makeKey: { testKey("key-b") }, database: device.makeDatabase)
        }

        // The local side refuses the apply: the record waits as a parked apply
        let refusing = InMemoryCloudLocal()
        await refusing.setRefusing(true)
        let first = try engine(refusing)
        await first.start()
        _ = await first.fetch()
        #expect(await refusing.values(split) == nil)
        #expect(await first.waitingRecordCount() == 1)

        // The next start retries the apply, and the app ends inside it
        let ending = EndingLocal()
        let second = try engine(ending)
        let starting = Task { await second.start() }
        await ending.reached()

        let local = InMemoryCloudLocal()
        let third = try engine(local)
        await third.start()
        #expect(await local.values(split) == values)
        #expect(await third.waitingRecordCount() == 0)

        ending.release()
        _ = await starting.value
    }

    @Test func aParkedApplyIsKeptWhenTheRecordTurnsUnreadableAndRunsOnceItIsReadable() async throws {
        let pair = try await Pair()
        let split = recordID("split.unreadable")
        let values: [String: CloudValue] = ["name": "Receipts", "rule": "label:receipts"]
        try await pair.a.edit(split, values)
        await pair.a.sync.sync()
        pair.keychain.deliver()
        await pair.b.local.setRefusing(true)
        _ = await pair.b.sync.fetch()
        #expect(await pair.b.local.values(split) == nil)
        #expect(await pair.b.sync.waitingRecordCount() == 1)

        // The server then reports the record as unreadable
        await pair.b.sync.handle(.recordsFetched(modified: [], deleted: [], unreadable: [split]))
        #expect(await pair.b.sync.unreadableRecordIDs() == [split], "held while unreadable")

        // Readable again (fetched by id) with the same content: the pending apply still reaches the local side
        await pair.b.local.setRefusing(false)
        _ = await pair.b.sync.fetch()
        #expect(await pair.b.local.values(split) == values)
        #expect(await pair.b.sync.waitingRecordCount() == 0)
        #expect(await pair.b.sync.unreadableRecordIDs().isEmpty)
    }

    @Test func aRecordNewToTheEngineIsDatedByItsEditNeverLaterThanNow() async throws {
        let pair = try await Pair()
        let split = recordID("split.dated")
        let edited = pair.clock.now.addingTimeInterval(-3_600)
        try await pair.a.sync.recordLocalChange(split, type: "Split", values: ["name": "Old"], editedAt: edited)
        #expect(await pair.a.sync.document(split)?.version?.millis == Int64(edited.timeIntervalSince1970 * 1000))

        let future = recordID("split.future")
        try await pair.a.sync.recordLocalChange(future, type: "Split", values: ["name": "Later"],
                                               editedAt: pair.clock.now.addingTimeInterval(3_600))
        let stamp = try #require(await pair.a.sync.document(future)?.version)
        #expect(stamp.millis <= Int64(pair.clock.now.timeIntervalSince1970 * 1000) + 1, "never dated after now")

        let unknown = recordID("split.unknown")
        try await pair.a.sync.recordLocalChange(unknown, type: "Split", values: ["name": "Kept"], editedAt: .distantPast)
        #expect(await pair.a.sync.document(unknown)?.version?.millis == 1, "the earliest clock that is not a seed")

        // A value A sends late, dated by its older edit, never beats B's newer edit
        let shared = recordID("split.shared")
        let before = pair.clock.now
        pair.later()
        try await pair.b.edit(shared, ["name": "New"])
        await pair.b.sync.sync()
        pair.later()
        try await pair.a.sync.recordLocalChange(shared, type: "Split", values: ["name": "Old"], editedAt: before)
        // A first meets B's record before B's key reaches it, so A reads and merges it on its next pass
        await pair.share()
        await pair.a.sync.sync()
        await pair.b.sync.sync()
        #expect(await pair.b.local.values(shared)?["name"] == "New")
        #expect(await pair.a.local.values(shared)?["name"] == "New")
    }
}

/// A local side whose first apply never returns until released, as if the app ended there; it then refuses
private final class EndingLocal: CloudSyncLocal {
    private struct State {
        var arrived = false
        var released = false
        var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
        var releaseWaiter: CheckedContinuation<Void, Never>?
    }

    private struct Ended: Error {}

    private let state = Mutex(State())

    func reached() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.arrived { return true }
                state.arrivalWaiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func release() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            defer { state.releaseWaiter = nil }
            return state.releaseWaiter
        }
        waiter?.resume()
    }

    func apply(_ change: CloudLocalChange) async throws {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.arrived = true
            defer { state.arrivalWaiters = [] }
            return state.arrivalWaiters
        }
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.released { return true }
                state.releaseWaiter = continuation
                return false
            }
            if now { continuation.resume() }
        }
        throw Ended()
    }
}
