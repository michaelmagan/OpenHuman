import Foundation
import MailFeatures
import MailTheme
import OpenHumanCloudSync
import OpenHumanCloudSyncAdapters
import OpenHumanCloudSyncTesting
import OpenHumanCore
import OpenHumanStore
import Synchronization

func testKey(_ id: String) -> CloudKey {
    var bytes = Array(id.utf8.prefix(32))
    bytes += Array(repeating: 0x5A, count: 32 - bytes.count)
    return CloudKey(id: id, material: Data(bytes))
}

func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("adapter-tests-" + UUID().uuidString, isDirectory: true)
}

func openStore(at directory: URL) throws -> MailStore {
    try MailStore.open(StoreOptions(location: StoreLocation(directory: directory), processKind: .test, appVersion: "test"))
}

enum NodeError: Error { case noAccount }

/// A value behind a lock that closures can capture (`Mutex` itself cannot be captured by an escaping closure)
final class Locked<Value: Sendable>: Sendable {
    private let lock: Mutex<Value>
    init(_ value: Value) { lock = Mutex(value) }
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&$0) } }
}

/// One device: a real store in a temporary folder, the four adapters, the reconciler, an engine on the shared fake cloud
/// and the sync service that drives them, as the app runs it
final class Node: @unchecked Sendable {  // UserDefaults is thread-safe
    let name: String
    let directory: URL
    let store: MailStore
    let defaults: UserDefaults
    let settings: SettingsStore
    let ledger: AdapterLedger
    let reconciler: CloudReconciler
    let engine: CloudSync
    let device: FakeCloudDevice
    let service: CloudSyncService
    let placement: Locked<[[AccountID?]]>
    let identity: Locked<String>
    let email: String
    /// Holds or fails what the engine asks of the fake cloud, and reports chosen records as unreadable
    let control: DatabaseControl
    /// Holds the next full snapshot of the settings adapter, so a test can act while a pass is inside the reconciler
    let settingsSnapshotGate: GateSlot

    /// `start` false builds everything but leaves the service off, so a test can shape local data first. `engineFile`
    /// keeps the engine's store in `engineStoreFile` instead of memory.
    init(_ name: String, email: String = "me@example.test", cloud: FakeCloudAccount, keychain: FakeSyncedKeychain,
         clock: TestClock, addAccount: Bool = true, start: Bool = true, iCloudUser: String = "icloud-user-1",
         engineFile: Bool = false) async throws {
        let directory = temporaryDirectory()
        let store = try openStore(at: directory)
        let defaults = UserDefaults(suiteName: "adapter-tests-" + UUID().uuidString)!
        let settings = SettingsStore(defaults: defaults)
        let ledger = AdapterLedger()
        if addAccount { _ = try store.addAccount(email: email, displayName: nil, scopes: []) }
        let sink = Locked<[[AccountID?]]>([])
        let slot = GateSlot()
        let adapters: [any CloudAdapter] = [
            SplitsAdapter(store: store), RemovedDefaultSplitsAdapter(store: store), ImportanceRulesAdapter(store: store),
            SnippetsAdapter(store: store),
            GatedAdapter(SettingsAdapter(store: store, userDefaults: [nil: settings]), slot: slot),
        ]
        let reconciler = CloudReconciler(adapters: adapters, ledger: ledger, accountInstances: { try? store.accountInstances() },
                                         placement: { accounts in sink.withLock { $0.append(accounts) } })
        let device = FakeCloudDevice(account: cloud)
        let control = DatabaseControl()
        let engineStore: CloudSyncStoreLocation = engineFile ? .file(Node.engineStoreFile(in: directory)) : .inMemory
        let engine = try CloudSync(store: engineStore,
                                   configuration: CloudSync.Configuration(deviceID: "device-" + name.lowercased(),
                                                                          types: reconciler.recordTypes),
                                   keys: keychain.store(for: name), local: reconciler, clock: clock,
                                   makeKey: { testKey("key-" + name.lowercased()) }, database: control.wrap(device.makeDatabase))
        reconciler.attach(engine)
        let identity = Locked(iCloudUser)
        self.service = CloudSyncService(engine: engine, reconciler: reconciler, ledger: ledger, clock: clock,
                                        timing: .init(debounce: .seconds(1), foregroundInterval: nil),
                                        offMarker: directory.appendingPathComponent("cloud-sync.off"),
                                        accountIdentity: { identity.withLock { $0 } })
        self.identity = identity
        self.control = control
        self.settingsSnapshotGate = slot
        self.placement = sink
        self.name = name
        self.email = email
        self.directory = directory
        self.store = store
        self.defaults = defaults
        self.settings = settings
        self.ledger = ledger
        self.reconciler = reconciler
        self.engine = engine
        self.device = device
        if start { await service.start() }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func engineStoreFile(in directory: URL) -> URL {
        directory.appendingPathComponent("cloud-sync.sqlite")
    }

    var account: AccountID {
        get throws {
            guard let item = try store.accounts().first(where: { $0.email == email }) else { throw NodeError.noAccount }
            return item.id
        }
    }

    /// Fetch and apply, look for local edits, send: one pass of the service
    func sync() async {
        await service.syncNow()
    }
}

struct World {
    let clock = TestClock()
    let cloud = FakeCloudAccount()
    let keychain = FakeSyncedKeychain()

    func node(_ name: String, email: String = "me@example.test", addAccount: Bool = true, start: Bool = true) async throws -> Node {
        try await Node(name, email: email, cloud: cloud, keychain: keychain, clock: clock, addAccount: addAccount, start: start)
    }

    func later() { clock.advance(by: .seconds(1)) }

    /// Both devices sync until nothing moves
    func settle(_ a: Node, _ b: Node) async {
        for _ in 0..<3 {
            await a.sync()
            keychain.deliver()
            await b.sync()
        }
        await a.sync()
    }

    func records(_ zone: CloudZoneID, prefix: String) -> [CloudRecord] {
        cloud.records(in: zone).filter { $0.id.name.hasPrefix(prefix) }
    }
}

func splitNames(_ node: Node) throws -> [String] {
    try node.store.splits(account: node.account).map(\.name).sorted()
}

enum ThemeFixture {
    static let key = UserDefaultsThemePreferencesStore.key
    static let defaultLightID = BuiltinThemeID.systemLight

    static func preferencesData(light: String) -> Data {
        (try? JSONEncoder().encode(ThemePreferences(lightThemeID: light))) ?? Data()
    }

    static func lightID(_ data: Data) -> String? {
        (try? JSONDecoder().decode(ThemePreferences.self, from: data))?.lightThemeID
    }
}

/// A point the code under test waits at until the test opens it
final class TestGate: Sendable {
    private struct State {
        var arrived = false
        var open = false
        var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
        var openWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    /// Returns once the code under test is waiting here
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

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.open = true
            defer { state.openWaiters = [] }
            return state.openWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Called by the code under test: waits until the test opens the gate
    func arrive() async {
        let arrivals = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.arrived = true
            defer { state.arrivalWaiters = [] }
            return state.arrivalWaiters
        }
        for waiter in arrivals { waiter.resume() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.open { return true }
                state.openWaiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
}

/// Holds at most one armed gate; the next caller takes it
final class GateSlot: Sendable {
    private let gate = Mutex<TestGate?>(nil)

    func arm() -> TestGate {
        let armed = TestGate()
        gate.withLock { $0 = armed }
        return armed
    }

    func take() -> TestGate? {
        gate.withLock { current in
            defer { current = nil }
            return current
        }
    }
}

/// An adapter whose next full snapshot can be held at a gate
struct GatedAdapter: CloudAdapter {
    let inner: any CloudAdapter
    let slot: GateSlot

    init(_ inner: any CloudAdapter, slot: GateSlot) {
        self.inner = inner
        self.slot = slot
    }

    var recordTypes: [CloudRecordType] { inner.recordTypes }
    func owns(_ id: CloudRecordID) -> Bool { inner.owns(id) }
    func typeName(for id: CloudRecordID) -> String { inner.typeName(for: id) }

    func snapshot() async throws -> [CloudRecordID: [String: CloudValue]] {
        if let gate = slot.take() { await gate.arrive() }
        return try await inner.snapshot()
    }

    func snapshot(of id: CloudRecordID) async throws -> [String: CloudValue]? { try await inner.snapshot(of: id) }
    func seedValues(for id: CloudRecordID) async -> [String: CloudValue]? { await inner.seedValues(for: id) }
    func absenceMeansDeletion(_ id: CloudRecordID, last: [String: CloudValue]) async -> Bool {
        await inner.absenceMeansDeletion(id, last: last)
    }
    func deletesByField(_ id: CloudRecordID) -> Bool { inner.deletesByField(id) }
    func apply(_ id: CloudRecordID, values: [String: CloudValue]?, context: AdapterContext) async throws -> ApplyResult {
        try await inner.apply(id, values: values, context: context)
    }
    func prepareUpload(_ id: CloudRecordID, values: [String: CloudValue],
                       existing: [String: CloudValue]?) async throws -> [String: CloudValue] {
        try await inner.prepareUpload(id, values: values, existing: existing)
    }
    func accountEmail(of id: CloudRecordID, values: [String: CloudValue]) -> String? { inner.accountEmail(of: id, values: values) }
    func modifiedAt(_ id: CloudRecordID) async -> Date? { await inner.modifiedAt(id) }
}

/// Hands each apply to the reconciler, holding the next one at a gate first when one is armed
final class GatedLocal: CloudSyncLocal {
    let inner: CloudReconciler
    let slot: GateSlot

    init(_ inner: CloudReconciler, slot: GateSlot) {
        self.inner = inner
        self.slot = slot
    }

    func apply(_ change: CloudLocalChange) async throws {
        if let gate = slot.take() { await gate.arrive() }
        try await inner.apply(change)
    }
}

/// Stands between one device's engine and the fake cloud: holds the next account check, fails fetches, reports chosen
/// records as fetched but unreadable, and can make a cancel wait for the deliveries in flight (as CloudKit's does)
final class DatabaseControl: Sendable {
    private struct State {
        var accountCheck: TestGate?
        var failFetches = false
        var unreadable: Set<String> = []
        var cancelWaitsForDeliveries = false
        var onCancel: (@Sendable () -> Void)?
        var deliveries = 0
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func holdNextAccountCheck() -> TestGate {
        let gate = TestGate()
        state.withLock { $0.accountCheck = gate }
        return gate
    }

    func setFailFetches(_ fail: Bool) {
        state.withLock { $0.failFetches = fail }
    }

    /// Records with these names arrive as unreadable (as a record CloudKit could not hand over would)
    func setUnreadable(_ names: Set<String>) {
        state.withLock { $0.unreadable = names }
    }

    var unreadable: Set<String> { state.withLock { $0.unreadable } }

    /// From now on a cancel first runs `onCancel`, then waits until no delivery to the engine is in flight
    func makeCancelWaitForDeliveries(onCancel: @escaping @Sendable () -> Void) {
        state.withLock {
            $0.cancelWaitsForDeliveries = true
            $0.onCancel = onCancel
        }
    }

    func deliveryStarted() {
        state.withLock { $0.deliveries += 1 }
    }

    func deliveryFinished() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.deliveries -= 1
            guard state.deliveries == 0 else { return [] }
            defer { state.idleWaiters = [] }
            return state.idleWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func cancelling() async {
        let (waits, hook) = state.withLock { ($0.cancelWaitsForDeliveries, $0.onCancel) }
        guard waits else { return }
        hook?()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                if state.deliveries == 0 { return true }
                state.idleWaiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
    var failsFetches: Bool { state.withLock { $0.failFetches } }

    func takeAccountCheck() -> TestGate? {
        state.withLock { state in
            defer { state.accountCheck = nil }
            return state.accountCheck
        }
    }

    func wrap(_ factory: @escaping CloudDatabaseFactory) -> CloudDatabaseFactory {
        { [self] engineState, delegate in
            let proxy = DelegateProxy(delegate, control: self)
            return ControlledDatabase(inner: factory(engineState, proxy), proxy: proxy, control: self)
        }
    }
}

final class DelegateProxy: CloudDatabaseDelegate {
    private struct Target {
        weak var delegate: (any CloudDatabaseDelegate)?
    }

    private let target: Mutex<Target>
    private let control: DatabaseControl

    init(_ delegate: any CloudDatabaseDelegate, control: DatabaseControl) {
        target = Mutex(Target(delegate: delegate))
        self.control = control
    }

    private var delegate: (any CloudDatabaseDelegate)? { target.withLock { $0.delegate } }

    func nextBatch(for pending: [CloudPendingChange]) async -> CloudBatch? {
        await delegate?.nextBatch(for: pending)
    }

    func handle(_ event: CloudEvent) async {
        control.deliveryStarted()
        guard case .recordsFetched(let modified, let deleted, let unreadable) = event else {
            await delegate?.handle(event)
            control.deliveryFinished()
            return
        }
        let names = control.unreadable
        let hidden = modified.filter { names.contains($0.id.name) }.map(\.id)
        await delegate?.handle(.recordsFetched(modified: modified.filter { !names.contains($0.id.name) }, deleted: deleted,
                                               unreadable: unreadable + hidden))
        control.deliveryFinished()
    }
}

final class ControlledDatabase: CloudDatabase {
    private let inner: any CloudDatabase
    private let proxy: DelegateProxy
    private let control: DatabaseControl

    init(inner: any CloudDatabase, proxy: DelegateProxy, control: DatabaseControl) {
        self.inner = inner
        self.proxy = proxy
        self.control = control
    }

    func addZoneChanges(_ changes: [CloudPendingZoneChange]) async { await inner.addZoneChanges(changes) }
    func addRecordChanges(_ changes: [CloudPendingChange]) async { await inner.addRecordChanges(changes) }

    func fetchChanges() async throws {
        if control.failsFetches { throw CloudError.networkFailure }
        try await inner.fetchChanges()
    }

    func sendChanges() async throws { try await inner.sendChanges() }

    func accountStatus() async throws -> CloudAccountStatus {
        if let gate = control.takeAccountCheck() { await gate.arrive() }
        return try await inner.accountStatus()
    }

    func fetchRecords(_ ids: [CloudRecordID]) async throws {
        if control.failsFetches { throw CloudError.networkFailure }
        try await inner.fetchRecords(ids)
    }

    func cancel() async {
        await control.cancelling()
        await inner.cancel()
    }
}
