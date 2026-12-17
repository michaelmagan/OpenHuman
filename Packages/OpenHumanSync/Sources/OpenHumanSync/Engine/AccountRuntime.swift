import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore
import Synchronization

struct RuntimeEnvironment: Sendable {
    let store: MailStore
    let clock: any OHClock
    let emit: @Sendable (EngineEvent) -> Void
    let connectivity: ConnectivityHub
    let progress: ProgressHub
    let reachability: Reachability
    let pollInterval: Duration
    let syncSettings: SyncSettings
    let downloadBodies: SettingKey<Bool>
    let jitter: Duration
    let metrics: @Sendable (String) -> SyncMetricsCollector?
    let runnerOverride: (@Sendable (ScheduleKind, RunnerContext) -> (any ScheduleRunner)?)?
    // Drafts open in this process's composers: a due scheduled send waits while its draft is open
    var openDrafts: OpenDraftRegistry = .shared
}

struct RefreshOutcome: Sendable {
    var sync: Result<SyncReport, any Error>?
    var operations: OperationDrainer.PassReport?
}

final class StopFlag: Sendable {
    private let raised = Mutex(false)
    var isRaised: Bool { raised.withLock { $0 } }
    func raise() { raised.withLock { $0 = true } }
}

actor AccountRuntime {
    enum PollState: Sendable, Equatable { case idle, running, stoppedNeedsReauth, stopped }

    static let syncAfterWrite: Duration = .seconds(3)
    static let scheduleLabelWarning = 2_000
    static let offlineLivenessRun: Duration = PollSchedule.maxBackoff

    nonisolated let account: AccountID
    nonisolated let email: String
    nonisolated let api: any GmailAPI
    nonisolated let syncer: AccountSyncer
    nonisolated let gate: BackfillGate
    nonisolated let draftEchoes: DraftEchoCache
    nonisolated let writable: Bool
    nonisolated let schedulerKinds: Set<ScheduleKind>
    private let env: RuntimeEnvironment
    private let log = Log(.sync)

    private(set) var drainer: OperationDrainer?
    private(set) var scheduler: Scheduler?
    private(set) var pollState: PollState = .idle
    private(set) var completedRuns = 0
    private(set) var failedRuns = 0
    private(set) var nextPollAt: Date?
    private(set) var syncSoonAt: Date?
    private(set) var active = true
    private var pollTask: Task<Void, Never>?
    private var sleeper: Task<Void, Error>?
    private var poked = false
    private var syncSoonTask: Task<Void, Never>?
    private var watchers: [Task<Void, Never>] = []
    private var lastReportedPhase: SyncPhase?
    private var lastReportedOldest: Date?
    private var budgetWarned = false
    private var refreshStop: StopFlag?
    private var offlineSkipStartedAt: Date?

    init(account: AccountItem, api: any GmailAPI, writable: Bool, schedulerKinds: Set<ScheduleKind>,
         env: RuntimeEnvironment) {
        self.account = account.id
        self.email = account.email
        self.api = api
        self.writable = writable
        self.schedulerKinds = schedulerKinds
        self.env = env
        let reachability = env.reachability
        let gate = BackfillGate(isReachable: { reachability.isReachable })
        self.gate = gate
        let draftEchoes = DraftEchoCache()
        self.draftEchoes = draftEchoes
        let store = env.store
        let downloadBodies = env.downloadBodies
        syncer = AccountSyncer(account: account.id, store: env.store, api: api, clock: env.clock,
                               settings: env.syncSettings, metrics: env.metrics(account.email), gate: gate,
                               bodyPolicy: { Self.bodyPolicy(store, downloadBodies: downloadBodies) },
                               muting: writable ? env.store : nil, blocking: writable ? env.store : nil,
                               draftEchoes: draftEchoes)
    }

    static func bodyPolicy(_ store: MailStore, downloadBodies: SettingKey<Bool> = .downloadBodies) -> BodyDownloadPolicy {
        BodyDownloadPolicy(enabled: (try? store.setting(downloadBodies, scope: .global)) ?? downloadBodies.defaultValue,
                           maxMessages: ((try? store.setting(.bodyMaxMessages, scope: .global)) ?? nil))
    }

    func start() async {
        guard pollState == .idle else { return }
        pollState = .running
        let last = (try? env.store.syncStatus(account: account))?.lastSuccessAt
        env.connectivity.set(account, .online(syncing: true, lastSyncAt: last))
        if writable {
            let drainer = makeDrainer()
            self.drainer = drainer
            await drainer.start()
        }
        if !schedulerKinds.isEmpty { scheduler = makeScheduler(startedAt: env.clock.now) }
        startWatchers()
        pollTask = Task { await self.pollLoop() }
    }

    func stop() async {
        pollState = .stopped
        refreshStop?.raise()
        pollTask?.cancel()
        pollTask = nil
        sleeper?.cancel()
        syncSoonTask?.cancel()
        for watcher in watchers { watcher.cancel() }
        watchers = []
        env.progress.set(account, nil)
        await scheduler?.stop()
        await drainer?.stop()
        await syncer.cancel()
    }

    func pokeSync() {
        poked = true
        sleeper?.cancel()
    }

    func pokeDrainer() async { await drainer?.poke() }

    func pokeScheduler() async { await scheduler?.poke() }

    func setActive(_ isActive: Bool) {
        let wasActive = active
        active = isActive
        if isActive && !wasActive { pokeSync() }
    }

    func syncSoon(after appliedAt: Date) {
        guard pollState != .stopped else { return }
        let deadline = appliedAt.addingTimeInterval(Self.syncAfterWrite.timeInterval)
        if let armed = syncSoonAt, armed >= deadline { return }
        syncSoonTask?.cancel()
        let clock = env.clock
        syncSoonAt = deadline
        syncSoonTask = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            await self?.syncSoonFired(deadline)
        }
    }

    private func syncSoonFired(_ deadline: Date) {
        if syncSoonAt == deadline { syncSoonAt = nil }
        pokeSync()
    }

    func syncNow(reason: String) async throws -> SyncReport {
        guard pollState != .stopped else {
            throw EngineError.requiresApp("account \(account.rawValue) is not synced by this process")
        }
        let result = await runSync(reason: reason)
        await scheduler?.poke()
        return try result.get()
    }

    func refresh(until deadline: Date, maxOperations: Int) async -> RefreshOutcome {
        var outcome = RefreshOutcome()
        let clock = env.clock
        // Why: a pass that began during the engine's stop() can still hold this runtime after the lease is released
        func open() -> Bool { pollState != .stopped && clock.now < deadline && !Task.isCancelled }
        guard open() else { return outcome }
        outcome.sync = await Self.racing(deadline, clock: clock) { await self.backgroundSync() }
        guard writable else { return outcome }
        if !schedulerKinds.isEmpty, open() {
            if let scheduler {
                await scheduler.poke()
            } else {
                let scheduler = makeScheduler()
                _ = await Self.racing(deadline, clock: clock) { await scheduler.runPass(now: clock.now) }
            }
        }
        guard open() else { return outcome }
        outcome.operations = await drainUninterrupted(limit: maxOperations, deadline: deadline)
        return outcome
    }

    private func backgroundSync() async -> Result<SyncReport, Error> {
        let syncer = self.syncer
        return await withTaskCancellationHandler {
            await runSync(reason: "background", rerun: false, backfill: false)
        } onCancel: {
            Task { await syncer.cancelRun() }
        }
    }

    // Why: a cancelled write may already have reached Gmail and a first draft upload is then repeated, so only new ops stop
    private func drainUninterrupted(limit: Int, deadline: Date) async -> OperationDrainer.PassReport {
        let drainer = self.drainer ?? makeDrainer()
        let stop = StopFlag()
        refreshStop = stop
        defer { refreshStop = nil }
        let pass = Task { await drainer.drainOnce(limit: limit, deadline: deadline, shouldStop: { stop.isRaised }) }
        return await withTaskCancellationHandler { await pass.value } onCancel: { stop.raise() }
    }

    private static func racing<T: Sendable>(_ deadline: Date, clock: any OHClock,
                                            _ work: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await clock.sleep(until: deadline)
                return nil
            }
            var value: T?
            while let lap = await group.next() {
                if let lap { value = lap }
                group.cancelAll()
            }
            return value
        }
    }

    private func pollLoop() async {
        var first = true
        while !Task.isCancelled {
            poked = false
            nextPollAt = nil
            if !first, let liveness = offlineSkipUntil() {
                await nap(until: liveness)
                continue
            }
            _ = await runSync(reason: first ? "launch" : "poll")
            if Task.isCancelled { break }
            if first {
                first = false
                await scheduler?.start()
            } else {
                await scheduler?.poke()
            }
            if pollState == .stoppedNeedsReauth {
                pollTask = nil
                break
            }
            if poked { continue }
            let failures = (try? env.store.syncStatus(account: account).consecutiveFailures) ?? 0
            let base = active ? env.pollInterval : env.pollInterval * 3
            let delay = PollSchedule.delay(base: base, consecutiveFailures: failures)
            await nap(until: env.clock.now.addingTimeInterval(delay.timeInterval))
        }
    }

    // Why: offline every poll fails after in-request retries; the network-up poke syncs, and one run per
    // offlineLivenessRun still goes out in case reachability is stuck on false
    private func offlineSkipUntil() -> Date? {
        guard !env.reachability.isReachable else {
            offlineSkipStartedAt = nil
            return nil
        }
        let now = env.clock.now
        let started = offlineSkipStartedAt ?? now
        let liveness = started.addingTimeInterval(Self.offlineLivenessRun.timeInterval)
        guard now < liveness else {
            offlineSkipStartedAt = now
            return nil
        }
        offlineSkipStartedAt = started
        return liveness
    }

    private func nap(until wake: Date) async {
        let clock = env.clock
        nextPollAt = wake
        let task = Task { try await clock.sleep(until: wake) }
        sleeper = task
        _ = try? await task.value
        sleeper = nil
    }

    private func runSync(reason: String, rerun: Bool = true, backfill: Bool = true) async -> Result<SyncReport, Error> {
        env.connectivity.update { states in
            if case let .online(_, last)? = states[account] { states[account] = .online(syncing: true, lastSyncAt: last) }
        }
        do {
            let report = try await syncer.sync(reason: reason, rerunIfRunning: rerun)
            completedRuns += 1
            await afterSuccess(backfill: backfill)
            return .success(report)
        } catch {
            if Task.isCancelled || AccountSyncer.code(error) == "cancelled" { return .failure(error) }
            failedRuns += 1
            await afterFailure(error)
            return .failure(error)
        }
    }

    private func afterSuccess(backfill: Bool) async {
        let status = try? env.store.syncStatus(account: account)
        let pollWasStopped = pollState == .stoppedNeedsReauth
        if pollWasStopped {
            pollState = .running
            if pollTask == nil { pollTask = Task { await self.pollLoop() } }
        }
        if writable { await resumeWrites(pollWasStopped: pollWasStopped) }
        let online = AccountConnectivity.online(syncing: false, lastSyncAt: status?.lastSuccessAt ?? env.clock.now)
        let reachability = env.reachability
        env.connectivity.update { states in
            states[account] = ConnectivityHub.afterRun(online, previous: states[account],
                                                       isReachable: reachability.isReachable)
        }
        reportPhase(status)
        warnAboutScheduleLabels()
        if backfill { await syncer.startBackfill() }
    }

    // Why: a sync that succeeds shows the sign-in works, so writes held after a refused one go out again
    private func resumeWrites(pollWasStopped: Bool) async {
        let resumed = await drainer?.resumeAfterReauth() ?? false
        guard resumed || pollWasStopped else { return }
        let stored = try? env.store.accounts().first { $0.id == account }
        guard stored?.status == .needsReauth else { return }
        try? env.store.setAccountStatus(account, .active)
        log.notice("account \(account.rawValue): signed in again, writes resumed")
    }

    private func afterFailure(_ error: Error) async {
        let code = AccountSyncer.code(error)
        let now = env.clock.now
        let last = (try? env.store.syncStatus(account: account))?.lastSuccessAt
        let reachability = env.reachability
        env.connectivity.update { states in
            let next = ConnectivityHub.afterFailure(error, now: now, previous: states[account], lastSyncAt: last)
            states[account] = ConnectivityHub.afterRun(next, previous: states[account],
                                                       isReachable: reachability.isReachable)
        }
        env.emit(.syncFailed(account, code))
        if case GmailError.reauthRequired = error {
            pollState = .stoppedNeedsReauth
            env.emit(.accountNeedsReauth(account))
            await syncer.stopBackfill()
        }
    }

    private func reportPhase(_ status: SyncStatus?) {
        guard let status else { return }
        guard status.phase != lastReportedPhase || status.backfillOldest != lastReportedOldest else { return }
        lastReportedPhase = status.phase
        lastReportedOldest = status.backfillOldest
        env.emit(.initialSyncProgress(account, phase: status.phase, oldest: status.backfillOldest))
    }

    private func progressChanged(_ value: SyncProgress) {
        guard pollState != .stopped else { return }
        env.progress.set(account, value)
        reportPhase(try? env.store.syncStatus(account: account))
    }

    private func warnAboutScheduleLabels() {
        guard !budgetWarned, let labels = try? env.store.labels(account: account) else { return }
        let count = labels.reduce(0) { n, label in
            if case .schedule = ScheduleLabel.parse(label.name) { return n + 1 }
            return n
        }
        guard count > Self.scheduleLabelWarning else { return }
        budgetWarned = true
        log.notice("account \(account.rawValue): \(count) schedule labels")
        env.emit(.scheduleLabelBudget(account, count: count))
    }

    private func makeDrainer() -> OperationDrainer {
        OperationDrainer(account: account, store: env.store, api: api, clock: env.clock, emit: env.emit,
                         onApplied: { [weak self] appliedAt in Task { await self?.syncSoon(after: appliedAt) } },
                         gate: gate, draftEchoes: draftEchoes)
    }

    // `startedAt`: set for the runtime's own scheduler, so a send-later draft already due when it starts is flagged
    // rather than sent. A background refresh's one-off pass leaves it nil and sends due drafts as before
    private func makeScheduler(startedAt: Date? = nil) -> Scheduler {
        let reachability = env.reachability
        let context = RunnerContext(account: account, store: env.store, syncer: syncer, api: api, clock: env.clock,
                                    jitter: env.jitter, emit: env.emit,
                                    pokeDrainer: { [weak self] in await self?.pokeDrainer() },
                                    isReachable: { reachability.isReachable }, labelsFreshness: LabelsFreshness())
        let openDrafts = env.openDrafts
        var runners: [any ScheduleRunner] = []
        for kind in [ScheduleKind.reminder, .snooze, .sendLater] where schedulerKinds.contains(kind) {
            if let replacement = env.runnerOverride?(kind, context) {
                runners.append(replacement)
                continue
            }
            switch kind {
            case .reminder: runners.append(ReminderRunner(context))
            case .snooze: runners.append(SnoozeRunner(context))
            case .sendLater:
                runners.append(SendLaterRunner(context, startedAt: startedAt,
                                               isDraftBeingEdited: { openDrafts.isOpen($0) }))
            }
        }
        let store = env.store
        return Scheduler(account: account, runners: runners, clock: env.clock,
                         isEnabled: { kind in (try? store.setting(EnginePolicy.settingKey(kind), scope: .global)) ?? true },
                         emit: env.emit)
    }

    private func startWatchers() {
        let store = env.store
        let account = self.account
        if writable {
            watchers.append(Task { [weak self] in
                var last = -1
                do {
                    for try await status in store.observeSyncStatus(account: account).values() {
                        if status.pendingOperations > last { await self?.pokeDrainer() }
                        last = status.pendingOperations
                    }
                } catch {}
            })
        }
        if scheduler != nil {
            watchers.append(Self.watch(store.observeReminders(account: account)) { [weak self] in await self?.pokeScheduler() })
            watchers.append(Self.watch(store.observeDrafts(account: account, states: [.scheduled])) { [weak self] in
                await self?.pokeScheduler()
            })
            for kind in schedulerKinds {
                watchers.append(Self.watch(store.observeSetting(EnginePolicy.settingKey(kind), scope: .global)) { [weak self] in
                    await self?.pokeScheduler()
                })
            }
            if schedulerKinds.contains(.sendLater) {
                // A scheduled send held while its composer was open goes out once the composer closes
                let closes = env.openDrafts.closes()
                watchers.append(Task { [weak self] in
                    for await _ in closes { await self?.pokeScheduler() }
                })
            }
        }
        watchers.append(Self.watch(store.observeSetting(SettingKey<Bool>.downloadBodies, scope: .global)) { [weak self] in
            await self?.syncer.bodySettingsChanged()
        })
        watchers.append(Self.watch(store.observeSetting(SettingKey<Int?>.bodyMaxMessages, scope: .global)) { [weak self] in
            await self?.syncer.bodySettingsChanged()
        })
        let progress = syncer.observeProgress()
        watchers.append(Task { [weak self] in
            for await value in progress { await self?.progressChanged(value) }
        })
    }

    private static func watch<T>(_ observation: StoreObservation<T>,
                                 onChange: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task {
            var first = true
            do {
                for try await _ in observation.values() {
                    if first { first = false; continue }
                    await onChange()
                }
            } catch {}
        }
    }
}
