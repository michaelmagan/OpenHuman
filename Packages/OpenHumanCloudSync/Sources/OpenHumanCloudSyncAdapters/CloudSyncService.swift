import Foundation
import OpenHumanCloudSync
import OpenHumanCore
import Synchronization

// Why: process-wide, so reports of a service built later never rank below those of an earlier one
private let reportCounter = Mutex<UInt64>(0)

/// Runs iCloud sync for one app: starts the engine, keeps the adapters and the engine in step and reports state.
///
/// A pass is fetch, apply and look for local edits, then send. It runs at launch, when the app comes to the front,
/// on a timer while the app is in front (a fallback for pushes CloudKit may not deliver), after local edits (debounced),
/// and when the system grants background time.
///
/// Nothing is sent from this device until one fetch from the current iCloud account has completed since the engine's
/// state was last reset: the reconciler sends nothing and the engine hands no queued record to CloudKit. The account's
/// identity is kept with the engine's state; when it changes, everything the engine and the ledger held is dropped
/// (local data stays), so entering any account, even one this device used before, is a first contact: the cloud's values
/// win and local values fill only what it lacks.
///
/// The engine is stopped, and its work in flight ended, before the ledger and the engine are reset; an apply that arrives
/// meanwhile is refused and waits in the engine, never on the reset.
///
/// Off stays off: every step that waits checks afterwards that sync was not turned off (or on again, or the iCloud
/// copy deleted) meanwhile, and a start that was overtaken stops the engine it started.
public actor CloudSyncService: CloudSyncControlling {
    public struct Timing: Sendable {
        /// Quiet time after the last local edit before edits are looked at
        public var debounce: Duration
        /// Gap between passes while the app is in front; nil turns the timer off
        public var foregroundInterval: Duration?
        /// A pass triggered by returning to the front is skipped when one ran within this time
        public var minimumGap: TimeInterval
        /// How long a background refresh waits for a pass that is already running
        public var backgroundWait: Duration

        public init(debounce: Duration = .seconds(2), foregroundInterval: Duration? = .seconds(120), minimumGap: TimeInterval = 5,
                    backgroundWait: Duration = .seconds(20)) {
            self.debounce = debounce
            self.foregroundInterval = foregroundInterval
            self.minimumGap = minimumGap
            self.backgroundWait = backgroundWait
        }
    }

    enum Marker {
        /// The iCloud account the engine's state belongs to
        static let account = "account"
        /// The iCloud account from which one fetch has completed since the engine's state was reset
        static let fetched = "fetched"
    }

    /// Stands for the account when its identity cannot be asked for (tests and tools without CloudKit)
    static let unknownAccount = "-"

    private let engine: CloudSync
    private let reconciler: CloudReconciler
    private let ledger: AdapterLedger
    private let clock: any OHClock
    private let timing: Timing
    private let offMarker: URL
    private let changeSources: [@Sendable () -> AsyncStream<Void>]
    private let accountIdentity: (@Sendable () async throws -> String)?
    private let report: @Sendable (CloudSyncSnapshot) -> Void
    private let idle = IdleSignal()

    private var snapshot = CloudSyncSnapshot(state: .starting)
    private var parked = 0
    private var watchers: [Task<Void, Never>] = []
    private var timer: Task<Void, Never>?
    private var scanScheduled = false
    private var lastChange: Date?
    private var passRunning = false
    private var passRequested = false
    private var requestedFetch = false
    private var lastPass: Date?
    private var inForeground = true
    private var isOff = false
    private var deleting = false
    private var switching = false
    /// Changes with every choice the user makes (off, on, delete); a step started under an older value gives up
    private var epoch = 0
    private var account = CloudSyncService.unknownAccount

    /// `accountIdentity` names the signed-in iCloud account (`CKContainer.userRecordID`); nil when it cannot be asked
    /// for, in which case account switches are noticed only through the engine.
    public init(engine: CloudSync, reconciler: CloudReconciler, ledger: AdapterLedger, clock: any OHClock,
                timing: Timing = Timing(), offMarker: URL, changeSources: [@Sendable () -> AsyncStream<Void>] = [],
                accountIdentity: (@Sendable () async throws -> String)? = nil,
                report: @escaping @Sendable (CloudSyncSnapshot) -> Void = { _ in }) {
        self.engine = engine
        self.reconciler = reconciler
        self.ledger = ledger
        self.clock = clock
        self.timing = timing
        self.offMarker = offMarker
        self.changeSources = changeSources
        self.accountIdentity = accountIdentity
        self.report = report
    }

    public var current: CloudSyncSnapshot { snapshot }

    /// True while a request waits for the running pass to finish
    var hasQueuedPass: Bool { passRunning && passRequested }

    // MARK: Lifecycle

    /// Starts the engine and runs the first pass. Does nothing but report when sync was turned off here.
    public func start() async {
        if FileManager.default.fileExists(atPath: offMarker.path) {
            isOff = true
            reconciler.setOff(true)
            publish(.off)
            await holdUploads()
            return
        }
        reconciler.setOff(false)
        publish(.starting)
        await begin(epoch)
    }

    private func isCurrent(_ started: Int) -> Bool {
        started == epoch && !isOff && !deleting
    }

    // Asked after every wait. False when a later choice overtook this step; when that choice was to turn sync off, the
    // engine this step may have started is stopped again.
    private func proceed(_ started: Int) async -> Bool {
        if isCurrent(started) { return true }
        if isOff { await engine.stop() }
        return false
    }

    private func begin(_ started: Int) async {
        guard isCurrent(started) else { return }
        await holdUploads()
        let status = await engine.start()
        guard await proceed(started) else { return }
        if case .needsConsent = status {
            await recoverFromAccountChange(chosen: false, started)
            return
        }
        guard status == .running else {
            publish(Self.state(for: status))
            return
        }
        guard await adoptCurrentAccount(started) else { return }
        await run(started)
    }

    private func run(_ started: Int) async {
        guard isCurrent(started) else { return }
        watchLocalChanges()
        startTimer()
        await pass(fetching: true)
    }

    public func syncNow() async {
        guard isActive else { return }
        await pass(fetching: true)
    }

    public func turnOffKeepLocal() async {
        epoch += 1
        isOff = true
        reconciler.setOff(true)
        reconciler.setUploadsAllowed(false)
        writeOffMarker()
        stopWatching()
        publish(.off)
        await engine.setUploadsHeld(true)
        await engine.stop()
    }

    public func turnOn() async {
        epoch += 1
        let started = epoch
        try? FileManager.default.removeItem(at: offMarker)
        isOff = false
        reconciler.setOff(false)
        publish(.starting)
        let status = await engine.status
        guard await proceed(started) else { return }
        switch status {
        case .needsConsent:
            await recoverFromAccountChange(chosen: true, started)
        case .deletedElsewhere, .deletedHere:
            // The engine waits for this choice: send everything this device holds again, once a fetch has shown what
            // the cloud holds now
            await holdUploads()
            await engine.setMarker(Marker.fetched, nil)
            let resumed = await engine.resume()
            guard await proceed(started) else { return }
            guard resumed == .running else {
                publish(Self.state(for: resumed))
                return
            }
            guard await adoptCurrentAccount(started) else { return }
            await run(started)
        default:
            await begin(started)
        }
    }

    /// Deletes the zones in iCloud without applying anything from them here, then forgets everything the engine and
    /// the ledger of this iCloud account held and turns sync off. Local data stays. Turning sync on later starts as a
    /// new device would.
    public func deleteICloudCopy() async throws {
        epoch += 1
        let wasOff = isOff
        deleting = true
        defer { deleting = false }
        stopWatching()
        reconciler.setDeleting(true)
        defer { reconciler.setDeleting(false) }
        await holdUploads()
        // Why: a pass that was running must not write to the ledger or queue uploads after they are cleared
        await waitForPassToFinish()
        if await engine.status != .running { _ = await engine.start() }
        do {
            try await engine.deleteCloudData()
        } catch {
            let text = "Couldn't delete the iCloud copy."
            if wasOff || isOff {
                await engine.stop()
                publish(.off, error: text, force: true)
            } else {
                await restoreUploadGate()
                publish(.failed(text), error: text)
                watchLocalChanges()
                startTimer()
            }
            throw error
        }
        // Why: stopped outside the reconciler's lock: stopping waits for the engine's work in flight, which may be an
        // apply that would wait for that lock
        await engine.stop()
        let ledger = self.ledger
        let engine = self.engine
        await reconciler.exclusively {
            ledger.clear()
            await engine.resetForNewAccount()
        }
        isOff = true
        reconciler.setOff(true)
        writeOffMarker()
        publish(.off, force: true)
    }

    // MARK: Uploads

    private func holdUploads() async {
        reconciler.setUploadsAllowed(false)
        await engine.setUploadsHeld(true)
    }

    private func allowUploads() async {
        await engine.setUploadsHeld(false)
        reconciler.setUploadsAllowed(true)
    }

    private func restoreUploadGate() async {
        if await engine.marker(Marker.fetched) == account, !isOff, !deleting {
            await allowUploads()
        } else {
            await holdUploads()
        }
    }

    // MARK: Account

    // Why: records and queued uploads belong to the iCloud account they were fetched from or made for; a different
    // account must never receive them, so the engine meets it as a new device would. The ledger goes too: what was
    // agreed with an account before the device left it says nothing about what that account holds now.
    private func adoptCurrentAccount(_ started: Int) async -> Bool {
        var current = Self.unknownAccount
        if let accountIdentity {
            do {
                current = try await accountIdentity()
            } catch {
                guard await proceed(started) else { return false }
                publish(.failed("iCloud isn't reachable."), error: "iCloud isn't reachable.")
                return false
            }
            guard await proceed(started) else { return false }
        }
        let stored = await engine.marker(Marker.account)
        guard await proceed(started) else { return false }
        if let stored, stored != current {
            guard await resetEngine(selecting: current, started) else { return false }
            let status = await engine.start()
            guard await proceed(started) else { return false }
            guard status == .running else {
                publish(Self.state(for: status))
                return false
            }
        } else if ledger.account != current {
            let ledger = self.ledger
            let selected = current
            await reconciler.exclusively { ledger.select(account: selected) }
        }
        if stored != current { await engine.setMarker(Marker.account, current) }
        account = current
        if await engine.marker(Marker.fetched) == current {
            await allowUploads()
        } else {
            await holdUploads()
        }
        return await proceed(started)
    }

    // Drops what the engine and the ledger hold and selects `current`, while no pass and no apply runs. The engine is
    // stopped first, outside the reconciler's lock, with applies refused meanwhile. When the engine's state cannot be
    // reset, the engine stays stopped with uploads held and the ledger untouched: nothing of the previous state is sent.
    private func resetEngine(selecting current: String, _ started: Int) async -> Bool {
        switching = true
        defer { switching = false }
        await holdUploads()
        await waitForPassToFinish()
        guard await proceed(started) else { return false }
        reconciler.setResetting(true)
        defer { reconciler.setResetting(false) }
        await engine.stop()
        let ledger = self.ledger
        let engine = self.engine
        let reset = await reconciler.exclusively { () async -> Bool in
            guard await engine.resetForNewAccount() else { return false }
            ledger.clear()
            ledger.select(account: current)
            return true
        }
        guard reset else {
            let text = "Couldn't switch iCloud accounts."
            publish(.failed(text), error: text)
            return false
        }
        return true
    }

    // The engine stopped because the iCloud account changed or signed out. The same account coming back resumes with
    // what this device holds; another account (or one that cannot be named, once the user chose to turn sync on)
    // starts from nothing.
    private func recoverFromAccountChange(chosen: Bool, _ started: Int) async {
        guard !switching else { return }
        let status = await engine.status
        guard await proceed(started) else { return }
        guard case .needsConsent = status else {
            if status != .running { publish(Self.state(for: status)) }
            return
        }
        var current: String?
        if let accountIdentity {
            current = try? await accountIdentity()
            guard await proceed(started) else { return }
        }
        let stored = await engine.marker(Marker.account)
        guard await proceed(started) else { return }
        let resumed: CloudSyncStatus
        if let current, current == stored {
            // Everything this device holds is sent again, once a fetch has shown what the cloud holds now
            await holdUploads()
            await engine.setMarker(Marker.fetched, nil)
            resumed = await engine.resume()
        } else if current != nil || chosen || accountIdentity == nil {
            guard await resetEngine(selecting: current ?? Self.unknownAccount, started) else { return }
            resumed = await engine.start()
        } else {
            publish(Self.state(for: status))
            return
        }
        guard await proceed(started) else { return }
        guard resumed == .running else {
            publish(Self.state(for: resumed))
            return
        }
        guard await adoptCurrentAccount(started) else { return }
        await run(started)
    }

    // MARK: Triggers

    public func appDidBecomeActive() async {
        inForeground = true
        guard !isOff, !deleting, !switching else { return }
        switch snapshot.state {
        case .unavailable, .starting:
            // An account that was missing or restricted may be fine now
            await begin(epoch)
            return
        case .needsAttention:
            await recoverFromAccountChange(chosen: false, epoch)
            return
        default:
            break
        }
        guard isActive else { return }
        startTimer()
        if let lastPass, clock.now.timeIntervalSince(lastPass) < timing.minimumGap { return }
        await pass(fetching: true)
    }

    public func appDidEnterBackground() async {
        inForeground = false
        timer?.cancel()
        timer = nil
    }

    /// A fetching pass inside the time the system granted. A pass already running is waited for (up to
    /// `Timing.backgroundWait`) and followed by a fetching pass.
    public func backgroundRefresh() async {
        guard isActive else { return }
        if passRunning {
            passRequested = true
            requestedFetch = true
            await waitForIdle(timing.backgroundWait)
        } else {
            await pass(fetching: true)
        }
    }

    public func localDataChanged() async {
        guard isActive else { return }
        lastChange = clock.now
        scheduleScan(after: timing.debounce)
    }

    private func scheduleScan(after wait: Duration) {
        guard !scanScheduled else { return }
        scanScheduled = true
        Task { [weak self, clock] in
            do { try await clock.sleep(for: wait) } catch { return }
            await self?.debounceElapsed()
        }
    }

    // A change inside the quiet time moves the scan back, so a burst of edits is looked at once
    private func debounceElapsed() async {
        scanScheduled = false
        if let lastChange {
            let quiet = clock.now.timeIntervalSince(lastChange)
            let needed = Self.seconds(timing.debounce)
            if quiet < needed {
                scheduleScan(after: .milliseconds(Int64(((needed - quiet) * 1000).rounded(.up))))
                return
            }
        }
        await scanNow()
    }

    /// Looks for local edits and sends them, without fetching. Used by the debounce and by tests.
    public func scanNow() async {
        guard isActive else { return }
        await pass(fetching: false)
    }

    // MARK: Passes

    private var isActive: Bool {
        guard !isOff, !deleting, !switching else { return false }
        switch snapshot.state {
        case .idle, .syncing, .failed: return true
        default: return false
        }
    }

    // One pass at a time. A request that arrives during a pass runs once more afterwards, so no edit waits for a timer;
    // if any of the waiting requests wanted a fetch, that pass fetches.
    private func pass(fetching: Bool) async {
        if passRunning {
            passRequested = true
            requestedFetch = requestedFetch || fetching
            return
        }
        passRunning = true
        idle.setBusy(true)
        var fetch = fetching
        repeat {
            passRequested = false
            requestedFetch = false
            await runPass(fetching: fetch)
            fetch = requestedFetch
        } while passRequested && !isOff && !deleting && !switching
        passRunning = false
        idle.setBusy(false)
        if !isOff, !deleting, !switching, case .needsConsent = await engine.status {
            await recoverFromAccountChange(chosen: false, epoch)
        }
    }

    private func runPass(fetching: Bool) async {
        guard !isOff, !deleting, !switching else { return }
        let startedAt = clock.now
        publish(.syncing)
        if fetching {
            // Complete means every change was fetched. A record fetched but unreadable keeps only its own id from being
            // sent (`CloudSync.unreadableRecordIDs`); it does not hold back the rest.
            let complete = await engine.fetch()
            if complete, !reconciler.uploadsAllowed, await engine.marker(Marker.account) == account,
               !isOff, !deleting, !switching {
                await engine.setMarker(Marker.fetched, account)
                if !isOff, !deleting, !switching { await allowUploads() }
            }
        }
        // Stopped by an account change during the fetch: nothing is compared against the old account's records
        guard !isOff, !deleting, !switching, await engine.status == .running else { return }
        // A fetch retries these itself; a scan applies what was stored but not applied (the app ended in between)
        if !fetching { await engine.retryPendingApplies() }
        guard !isOff, !deleting, !switching else { return }
        await reconciler.reconcile()
        guard !isOff, !deleting, !switching else { return }
        await engine.send()
        // Turned off while this pass ran: off stays off
        guard !isOff, !deleting, !switching else { return }
        lastPass = clock.now
        let status = await engine.status
        let pending = await engine.pendingUploadCount()
        parked = await engine.waitingRecordCount()
        let failure = await failureMessage(since: startedAt)
        switch status {
        case .running:
            if let failure {
                publish(.failed(failure), error: failure, pending: pending, synced: false)
            } else {
                publish(.idle, pending: pending, synced: true)
            }
        default:
            publish(Self.state(for: status), pending: pending)
        }
    }

    private func waitForPassToFinish() async {
        while passRunning { await idle.wait(UUID()) }
    }

    private func waitForIdle(_ limit: Duration) async {
        let id = UUID()
        let timeout = Task { [idle, clock] in
            do { try await clock.sleep(for: limit) } catch { return }
            idle.release(id)
        }
        await idle.wait(id)
        timeout.cancel()
    }

    private func failureMessage(since date: Date) async -> String? {
        let failures: Set<CloudDiagnostic.Kind> = [.fetchFailed, .sendFailed, .quotaExceeded, .keychainFailed, .storeFailed]
        let found = await engine.diagnostics(limit: 20).filter { $0.date >= date && failures.contains($0.kind) }
        guard let latest = found.last else { return nil }
        switch (latest.kind, latest.code) {
        case (.quotaExceeded, _), (_, "quotaExceeded"?): return "iCloud is full."
        case (.keychainFailed, _): return "The iCloud key isn't available."
        case (_, "networkUnavailable"?), (_, "networkFailure"?), (_, "notAuthenticated"?), (_, "serviceUnavailable"?):
            return "iCloud isn't reachable."
        default: return "Sync didn't finish. It will try again."
        }
    }

    private static func state(for status: CloudSyncStatus) -> ICloudSyncState {
        switch status {
        case .running: return .idle
        case .stopped: return .starting
        case .unavailable(let account):
            switch account {
            case .noAccount: return .unavailable("Sign in to iCloud in Settings.")
            case .restricted: return .unavailable("iCloud is restricted on this device.")
            default: return .unavailable("iCloud isn't available right now.")
            }
        case .needsConsent(let change):
            return .needsAttention(change == .signOut ? "Signed out of iCloud." : "The iCloud account changed.")
        case .deletedElsewhere: return .needsAttention("The iCloud copy was deleted on another device.")
        case .deletedHere: return .off
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }

    // Off stays off: nothing but `.off` is shown while sync is off, whatever a pass that was running reports
    private func publish(_ state: ICloudSyncState, error: String? = nil, pending: Int? = nil, synced: Bool = false,
                         force: Bool = false) {
        if isOff, state != .off, !force { return }
        snapshot.state = state
        snapshot.errorMessage = error
        if let pending { snapshot.pendingUploads = pending }
        snapshot.parkedRecords = parked
        if synced { snapshot.lastSync = clock.now }
        snapshot.sequence = reportCounter.withLock { counter in
            counter += 1
            return counter
        }
        report(snapshot)
    }

    private func writeOffMarker() {
        try? FileManager.default.createDirectory(at: offMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: offMarker.path, contents: Data())
    }

    // MARK: Watching

    private func watchLocalChanges() {
        stopWatching()
        for source in changeSources {
            let stream = source()
            watchers.append(Task { [weak self] in
                for await _ in stream { await self?.localDataChanged() }
            })
        }
    }

    private func stopWatching() {
        for task in watchers { task.cancel() }
        watchers = []
        timer?.cancel()
        timer = nil
    }

    private func startTimer() {
        timer?.cancel()
        timer = nil
        guard inForeground, let interval = timing.foregroundInterval else { return }
        timer = Task { [weak self, clock] in
            while !Task.isCancelled {
                do { try await clock.sleep(for: interval) } catch { return }
                await self?.timerFired()
            }
        }
    }

    private func timerFired() async {
        guard inForeground, isActive else { return }
        await pass(fetching: true)
    }
}

/// Lets callers wait, without blocking the service, until the running pass has finished
final class IdleSignal: Sendable {
    private struct State {
        var busy = false
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = Mutex(State())

    func setBusy(_ busy: Bool) {
        let release = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.busy = busy
            guard !busy else { return [] }
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in release { waiter.resume() }
    }

    func wait(_ id: UUID) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                guard state.busy else { return true }
                state.waiters[id] = continuation
                return false
            }
            if now { continuation.resume() }
        }
    }

    func release(_ id: UUID) {
        let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.resume()
    }
}
