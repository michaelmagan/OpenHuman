import Foundation
import MailFeatures
import OpenHumanCloudSync
import OpenHumanCloudSyncApple
import OpenHumanCore
import OpenHumanStore
import Synchronization

/// Everything the composition root decides about iCloud sync for one app.
public struct CloudSyncSetup: Sendable {
    public var store: MailStore
    /// The app's support directory: `cloud-sync.sqlite`, the adapter ledger and the off marker live here
    public var directory: URL
    /// One `SettingsStore` per UserDefaults domain whose synced keys follow the user (`nil` is the standard domain)
    public var userDefaults: [String?: SettingsStore]
    public var knownThemeIDs: @Sendable () -> Set<String>
    public var gate: CloudAvailabilityGate
    public var clock: any OHClock
    public var timing: CloudSyncService.Timing
    /// Builds the CloudKit side. Replaced by a fake database in tests.
    public var makeDatabase: @Sendable (_ container: String, _ assetFolder: URL) -> CloudDatabaseFactory
    /// Builds the key store for the shared keychain group. Replaced by a fake in tests.
    public var makeKeyStore: @Sendable (_ accessGroup: String?) -> any CloudKeyStore
    public var keychainGroups: @Sendable () -> [String]
    /// How long to wait before computing thread placement again after splits or rules arrived
    public var placementDelay: Duration
    /// Names the signed-in iCloud account of a container (its user record name). Replaced by a fake in tests.
    public var accountIdentity: @Sendable (_ container: String) async throws -> String

    public init(store: MailStore, directory: URL, userDefaults: [String?: SettingsStore] = [:],
                knownThemeIDs: @escaping @Sendable () -> Set<String> = { [] },
                gate: CloudAvailabilityGate = .live(), clock: any OHClock = SystemClock(),
                timing: CloudSyncService.Timing = .init(),
                makeDatabase: @escaping @Sendable (String, URL) -> CloudDatabaseFactory = { container, assets in
                    CloudKitDatabase.factory(containerIdentifier: container, assetFolder: assets)
                },
                makeKeyStore: @escaping @Sendable (String?) -> any CloudKeyStore = { KeychainCloudKeyStore(accessGroup: $0) },
                keychainGroups: @escaping @Sendable () -> [String] = { CloudEntitlements.current().keychainGroups },
                placementDelay: Duration = .seconds(1),
                accountIdentity: @escaping @Sendable (String) async throws -> String = { container in
                    try await CloudAccountIdentity.current(container: container)
                }) {
        self.store = store
        self.directory = directory
        self.userDefaults = userDefaults
        self.knownThemeIDs = knownThemeIDs
        self.gate = gate
        self.clock = clock
        self.timing = timing
        self.makeDatabase = makeDatabase
        self.makeKeyStore = makeKeyStore
        self.keychainGroups = keychainGroups
        self.placementDelay = placementDelay
        self.accountIdentity = accountIdentity
    }
}

/// Handle to a sync service that is starting or running. Hold it for the life of the app.
public final class CloudSyncHandle: Sendable {
    private struct Resolution {
        var setup: CloudSyncSetup?
        /// True while the controller is a no-op for a reason that may pass (no account yet, iCloud busy)
        var retryable = false
        var resolving = false
    }

    @MainActor public let status: ICloudStatus
    private let controllerBox: Mutex<any CloudSyncControlling>
    private let startup: Mutex<Task<Void, Never>?>
    private let resolution: Mutex<Resolution>

    @MainActor init(status: ICloudStatus, controller: any CloudSyncControlling, setup: CloudSyncSetup) {
        self.status = status
        controllerBox = Mutex(controller)
        startup = Mutex(nil)
        resolution = Mutex(Resolution(setup: setup))
    }

    /// The service that runs now: a no-op one until the gate has answered, and after it when iCloud is unavailable
    public var controller: any CloudSyncControlling { controllerBox.withLock { $0 } }

    func setController(_ controller: any CloudSyncControlling) { controllerBox.withLock { $0 = controller } }
    func setStartup(_ task: Task<Void, Never>) { startup.withLock { $0 = task } }

    /// Returns once the gate has answered and, when iCloud is available, the first pass has finished
    public func started() async {
        let task = startup.withLock { $0 }
        await task?.value
    }

    /// Asks the gate again when it said "not now"; returns once that answer is in
    public func appDidBecomeActive() async {
        await retryGateIfNeeded()
        await controller.appDidBecomeActive()
    }

    public func appDidEnterBackground() async { await controller.appDidEnterBackground() }

    public func backgroundRefresh() async {
        await retryGateIfNeeded()
        await controller.backgroundRefresh()
    }

    public func localDataChanged() async { await controller.localDataChanged() }

    func markRetryable(_ retryable: Bool) {
        resolution.withLock { $0.retryable = retryable }
    }

    private func retryGateIfNeeded() async {
        let setup = resolution.withLock { state -> CloudSyncSetup? in
            guard state.retryable, !state.resolving, let setup = state.setup else { return nil }
            state.resolving = true
            return setup
        }
        guard let setup else { return }
        let status = await MainActor.run { self.status }
        await CloudSyncBootstrap.resolve(setup, handle: self, status: status)
        resolution.withLock { $0.resolving = false }
    }
}

public enum CloudSyncBootstrap {
    public static let databaseName = "cloud-sync.sqlite"
    public static let ledgerName = "cloud-sync-ledger.json"
    public static let offMarkerName = "cloud-sync.off"
    public static let sharedKeychainGroupSuffix = "dev.openhuman.shared"

    /// Builds the status object at once and starts sync in the background. Without the iCloud entitlement, or without
    /// an iCloud account, the gate says so, nothing from CloudKit is created and the status reports the reason. A reason
    /// that may pass (no account, iCloud busy) is checked again when the app comes to the front.
    @MainActor
    public static func start(_ setup: CloudSyncSetup) -> CloudSyncHandle {
        let status = ICloudStatus(state: .starting)
        let handle = CloudSyncHandle(status: status, controller: NoOpCloudSync(reason: "Starting"), setup: setup)
        status.attach(ControllerProxy(handle))
        let task = Task {
            await resolve(setup, handle: handle, status: status)
        }
        handle.setStartup(task)
        return handle
    }

    static func resolve(_ setup: CloudSyncSetup, handle: CloudSyncHandle, status: ICloudStatus) async {
        switch await setup.gate.check() {
        case .unavailable(let reason):
            handle.setController(NoOpCloudSync(reason: reason.text))
            handle.markRetryable(reason != .missingEntitlement)
            await MainActor.run { status.update(CloudSyncSnapshot(state: .unavailable(reason.text))) }
        case .available(let container):
            do {
                let service = try makeService(setup, container: container, status: status)
                handle.setController(service)
                handle.markRetryable(false)
                await service.start()
            } catch {
                let text = "Couldn't start iCloud sync."
                handle.setController(NoOpCloudSync(reason: text))
                handle.markRetryable(true)
                await MainActor.run { status.update(CloudSyncSnapshot(state: .failed(text), errorMessage: text)) }
            }
        }
    }

    /// The service for an available container. Public so a test or tool can build one without the gate.
    public static func makeService(_ setup: CloudSyncSetup, container: String, status: ICloudStatus?) throws -> CloudSyncService {
        let store = setup.store
        let ledger = AdapterLedger(url: setup.directory.appendingPathComponent(ledgerName))
        let placement = PlacementScheduler(store: store, clock: setup.clock, delay: setup.placementDelay)
        let adapters: [any CloudAdapter] = [
            SplitsAdapter(store: store), RemovedDefaultSplitsAdapter(store: store), ImportanceRulesAdapter(store: store),
            SnippetsAdapter(store: store),
            SettingsAdapter(store: store, userDefaults: setup.userDefaults, knownThemeIDs: setup.knownThemeIDs),
        ]
        let reconciler = CloudReconciler(adapters: adapters, ledger: ledger,
                                         accountInstances: { try? store.accountInstances() },
                                         placement: { placement.request($0) })
        let group = setup.keychainGroups().first { $0.hasSuffix(sharedKeychainGroupSuffix) }
        let assets = setup.directory.appendingPathComponent("cloud-assets", isDirectory: true)
        let engine = try CloudSync(store: .file(setup.directory.appendingPathComponent(databaseName)),
                                   configuration: CloudSync.Configuration(types: reconciler.recordTypes),
                                   keys: setup.makeKeyStore(group), local: reconciler, clock: setup.clock,
                                   database: setup.makeDatabase(container, assets))
        reconciler.attach(engine)
        var sources: [@Sendable () -> AsyncStream<Void>] = [{ Self.pulses(of: store) }]
        for defaults in setup.userDefaults.values {
            sources.append { Self.pulses(of: defaults) }
        }
        let report: @Sendable (CloudSyncSnapshot) -> Void = { snapshot in
            guard let status else { return }
            Task { @MainActor in status.update(snapshot) }
        }
        let identity = setup.accountIdentity
        return CloudSyncService(engine: engine, reconciler: reconciler, ledger: ledger, clock: setup.clock, timing: setup.timing,
                                offMarker: setup.directory.appendingPathComponent(offMarkerName), changeSources: sources,
                                accountIdentity: { try await identity(container) }, report: report)
    }

    static func pulses(of store: MailStore) -> AsyncStream<Void> {
        let observation = store.observeSyncedState()
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await _ in observation.values() { continuation.yield() }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func pulses(of defaults: SettingsStore) -> AsyncStream<Void> {
        let changes = defaults.changes()
        return AsyncStream { continuation in
            let task = Task {
                for await _ in changes { continuation.yield() }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Forwards the status object's actions to whichever service the handle holds now
private struct ControllerProxy: CloudSyncControlling {
    let handle: CloudSyncHandle

    init(_ handle: CloudSyncHandle) { self.handle = handle }

    func syncNow() async { await handle.controller.syncNow() }
    func turnOffKeepLocal() async { await handle.controller.turnOffKeepLocal() }
    func turnOn() async { await handle.controller.turnOn() }
    func deleteICloudCopy() async throws { try await handle.controller.deleteICloudCopy() }
    func appDidBecomeActive() async { await handle.controller.appDidBecomeActive() }
    func appDidEnterBackground() async { await handle.controller.appDidEnterBackground() }
    func backgroundRefresh() async { await handle.controller.backgroundRefresh() }
    func localDataChanged() async { await handle.controller.localDataChanged() }
}

/// Collects accounts whose thread placement is stale and recomputes them once, after a quiet moment
final class PlacementScheduler: Sendable {
    private struct State {
        var accounts: Set<AccountID> = []
        var everything = false
        var scheduled = false
    }

    private let store: MailStore
    private let clock: any OHClock
    private let delay: Duration
    private let state = Mutex(State())

    init(store: MailStore, clock: any OHClock, delay: Duration) {
        self.store = store
        self.clock = clock
        self.delay = delay
    }

    func request(_ accounts: [AccountID?]) {
        let schedule = state.withLock { state -> Bool in
            for account in accounts {
                if let account { state.accounts.insert(account) } else { state.everything = true }
            }
            guard !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        guard schedule else { return }
        Task { [self] in
            try? await clock.sleep(for: delay)
            flush()
        }
    }

    /// Recomputes now what has been asked for
    func flush() {
        let (accounts, everything) = state.withLock { state -> (Set<AccountID>, Bool) in
            let taken = (state.accounts, state.everything)
            state = State()
            return taken
        }
        if everything {
            try? store.reevaluateImportance(account: nil)
        } else {
            for account in accounts.sorted() { try? store.reevaluateImportance(account: account) }
        }
    }
}
