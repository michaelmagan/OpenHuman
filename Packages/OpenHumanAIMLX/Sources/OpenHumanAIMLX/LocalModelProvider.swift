import Foundation
import OpenHumanAI
import OpenHumanAIModelStore

public final class LocalModelProvider: AIProvider {
    public let manifest: ModelManifest
    private let store: ModelStore
    private let allowsModelLoading: @Sendable () -> Bool
    let residency: ModelResidencyCoordinator
    let holder: SessionHolder

    public convenience init(
        manifest: ModelManifest, store: ModelStore, runtime: any LocalModelRuntime = UnlinkedLocalModelRuntime(),
        allowsModelLoading: @escaping @Sendable () -> Bool = { false }, idleTimeout: Duration = .seconds(60),
        residency: ModelResidencyCoordinator = .shared
    ) {
        self.init(
            manifest: manifest, store: store, runtime: runtime, allowsModelLoading: allowsModelLoading,
            idleTimeout: idleTimeout, residency: residency, sleep: SessionHolder.taskSleep)
    }

    init(
        manifest: ModelManifest, store: ModelStore, runtime: any LocalModelRuntime,
        allowsModelLoading: @escaping @Sendable () -> Bool, idleTimeout: Duration,
        residency: ModelResidencyCoordinator = .shared, sleep: @escaping SessionHolder.Sleeper
    ) {
        self.manifest = manifest
        self.store = store
        self.allowsModelLoading = allowsModelLoading
        self.residency = residency
        self.holder = SessionHolder(
            runtime: runtime, manifest: manifest, idleTimeout: idleTimeout, residency: residency, sleep: sleep)
    }

    public var id: AIProviderID { .local(manifest.id) }
    public var displayName: String { manifest.displayName }

    public func availability() async -> AIAvailability {
        switch await store.state(for: manifest) {
        case .ready:
            return allowsModelLoading() ? .available : .unavailable(reason: .disabledBySettings)
        case .downloading(let progress):
            return .unavailable(reason: .downloading(progress: progress.fraction))
        case .verifying:
            return .unavailable(reason: .downloading(progress: 1))
        case .idle, .failed, .cancelled:
            return .unavailable(reason: .modelNotDownloaded(sizeBytes: manifest.totalBytes))
        }
    }

    public func capabilities() async -> AICapabilities {
        let loaded = await holder.loadedContextSize
        return AICapabilities(
            contextTokens: loaded ?? manifest.declaredContextTokens, policyInputCap: nil,
            tokenCounting: await holder.hasTokenizer ? .exact : .heuristic, streaming: true,
            structuredOutput: .promptedJSON, dataLocation: .onDevice, typicalLatency: .interactive)
    }

    public func countTokens(_ text: String) async -> Int {
        if let count = await holder.countTokens(text) { return count }
        return TokenHeuristic.count(text)
    }

    public func modelVersion() async -> String? { "\(manifest.id)@\(manifest.revision)" }

    public func run(_ request: AIRequest) -> AsyncThrowingStream<AIEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { await self.produce(request, into: continuation) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func produce(_ request: AIRequest, into continuation: AsyncThrowingStream<AIEvent, Error>.Continuation) async {
        let leaseID: UInt64
        let outcome: Result<Void, Error>
        do {
            let availability = await availability()
            guard availability.isAvailable else {
                throw AIError.unavailable(availability.unavailableReason ?? .other("Unavailable"))
            }
            let admitted = try await holder.admissionEpoch()
            guard let directory = await store.installedDirectory(for: manifest) else {
                throw AIError.unavailable(.modelNotDownloaded(sizeBytes: manifest.totalBytes))
            }
            try Task.checkCancellation()
            let lease = try await holder.acquire(
                directory: directory, admitted: admitted,
                onCancel: { continuation.finish(throwing: AIError.cancelled) })
            leaseID = lease.id
            outcome = await generate(with: lease.session, request: request, into: continuation)
        } catch {
            continuation.finish(throwing: Self.normalized(error))
            return
        }
        await holder.release(leaseID)
        switch outcome {
        case .success:
            continuation.yield(.finished(usage: nil))
            continuation.finish()
        case .failure(let error):
            continuation.finish(throwing: Self.normalized(error))
        }
    }

    private func generate(
        with session: any LocalModelSession, request: AIRequest,
        into continuation: AsyncThrowingStream<AIEvent, Error>.Continuation
    ) async -> Result<Void, Error> {
        do {
            try Task.checkCancellation()
            guard allowsModelLoading() else { throw AIError.unavailable(.disabledBySettings) }
            if case .terminated = continuation.yield(.started(providerID: id, model: manifest.id)) {
                throw CancellationError()
            }
            let stream = session.generate(
                system: request.system, input: request.renderedInput(), maxTokens: request.output.maxTokens,
                temperature: request.temperature)
            for try await piece in stream where !piece.isEmpty {
                if case .terminated = continuation.yield(.textDelta(piece)) { throw CancellationError() }
            }
            try Task.checkCancellation()
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    private static func normalized(_ error: any Error) -> any Error {
        error is CancellationError ? AIError.cancelled : error
    }

    public func unload() async { await holder.evict(.critical) }

    public func handleMemoryPressure() async { await handleMemoryPressure(critical: false) }

    func handleMemoryPressure(critical: Bool) async { await holder.evict(critical ? .critical : .warning) }

    func withEvictionBarrier<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await holder.closeAdmission()
        do {
            let value = try await operation()
            await holder.reopenAdmission()
            return value
        } catch {
            await holder.reopenAdmission()
            throw error
        }
    }

    public var isLoaded: Bool { get async { await holder.isLoaded } }

    public func startMonitoringMemoryPressure() {
        residency.startMonitoringMemoryPressure()
    }
}

actor SessionHolder: ResidencyParticipant {
    typealias Sleeper = @Sendable (Duration) async throws -> Void

    static let taskSleep: Sleeper = { try await Task.sleep(for: $0) }
    static let unloadingError = AIError.unavailable(.other("The local model is being unloaded. Try again."))

    enum Eviction: Int, Comparable, Sendable {
        case idle, warning, critical
        static func < (lhs: Eviction, rhs: Eviction) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Lease: Sendable {
        let id: UInt64
        let session: any LocalModelSession
    }

    private struct LoadSlot {
        let id: UInt64
        let task: Task<Void, Error>
        var revoked = false
    }

    private struct Drain {
        var level: Eviction
        let task: Task<Void, Never>
    }

    private enum Admission {
        case open
        case closed
        case waiting(Task<Void, Never>)
    }

    private let runtime: any LocalModelRuntime
    private let manifest: ModelManifest
    let idleTimeout: Duration
    private let residency: ModelResidencyCoordinator
    private let residencyID: UInt64
    private let sleep: Sleeper
    private var session: (any LocalModelSession)?
    private var load: LoadSlot?
    private var leases: [UInt64: @Sendable () -> Void] = [:]
    private var leaseDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var waitingForLoad = 0
    private var drain: Drain?
    private var barrierDepth = 0
    private var epoch: UInt64 = 0
    private var lastIdentifier: UInt64 = 0
    private var idleTicket: UInt64 = 0
    private var idleTask: Task<Void, Never>?
    private(set) var ignoredIdleWakes = 0

    init(
        runtime: any LocalModelRuntime, manifest: ModelManifest, idleTimeout: Duration,
        residency: ModelResidencyCoordinator = .shared, sleep: @escaping Sleeper = SessionHolder.taskSleep
    ) {
        self.runtime = runtime
        self.manifest = manifest
        self.idleTimeout = idleTimeout
        self.residency = residency
        self.residencyID = residency.allocateID()
        self.sleep = sleep
        residency.register(id: residencyID, participant: self, manifestID: manifest.id)
    }

    deinit {
        idleTask?.cancel()
        residency.unregister(residencyID)
    }

    var isLoaded: Bool { session != nil }
    var loadedContextSize: Int? { session?.contextSize }
    var hasTokenizer: Bool { session != nil }
    var activeLeases: Int { leases.count }
    var acquirersWaitingForLoad: Int { waitingForLoad }
    var isEvicting: Bool { drain != nil }
    var admissionIsOpen: Bool {
        guard case .open = admission else { return false }
        return true
    }

    func countTokens(_ text: String) async -> Int? {
        guard case .open = admission, let session else { return nil }
        cancelIdleTimer()
        let id = issueLease(onCancel: {})
        let count = await session.countTokens(text)
        release(id)
        return count
    }

    func admissionEpoch() async throws -> UInt64 {
        try await awaitAdmission()
        return epoch
    }

    func acquire(directory: URL, admitted: UInt64, onCancel: @escaping @Sendable () -> Void) async throws -> Lease {
        try await awaitAdmission()
        guard admitted == epoch else { throw Self.unloadingError }
        cancelIdleTimer()
        if session == nil {
            let slot: LoadSlot
            if let load { slot = load } else { slot = startLoad(directory: directory) }
            waitingForLoad += 1
            do {
                try await slot.task.value
            } catch {
                waitingForLoad -= 1
                syncResidency()
                armIdleTimerIfQuiet()
                throw error
            }
            waitingForLoad -= 1
        }
        if Task.isCancelled {
            syncResidency()
            armIdleTimerIfQuiet()
            throw CancellationError()
        }
        guard case .open = admission, admitted == epoch, let session else {
            syncResidency()
            armIdleTimerIfQuiet()
            throw Self.unloadingError
        }
        return Lease(id: issueLease(onCancel: onCancel), session: session)
    }

    func release(_ id: UInt64) {
        guard leases.removeValue(forKey: id) != nil else { return }
        if leases.isEmpty {
            let waiters = leaseDrainWaiters
            leaseDrainWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        syncResidency(touchLRU: leases.isEmpty && session != nil)
        armIdleTimerIfQuiet()
    }

    func evict(_ level: Eviction) async {
        if drain == nil {
            cancelIdleTimer()
            drain = Drain(level: .idle, task: Task { await self.runDrain() })
        }
        raise(to: level)
        guard let task = drain?.task else { return }
        await task.value
    }

    func evictIfIdle() async -> Bool {
        guard leases.isEmpty, waitingForLoad == 0, load == nil else { return false }
        if let drain {
            await drain.task.value
            return session == nil
        }
        guard session != nil else { return true }
        guard barrierDepth == 0 else { return false }
        await evict(.idle)
        return session == nil
    }

    func evictForMemoryPressure(critical: Bool) async {
        await evict(critical ? .critical : .warning)
    }

    func closeAdmission() async {
        barrierDepth += 1
        epoch &+= 1
        syncResidency()
        await evict(.critical)
    }

    func reopenAdmission() {
        barrierDepth = max(0, barrierDepth - 1)
        syncResidency()
        armIdleTimerIfQuiet()
    }

    private var admission: Admission {
        if barrierDepth > 0 { return .closed }
        guard let drain else { return .open }
        return drain.level >= .warning ? .closed : .waiting(drain.task)
    }

    private func awaitAdmission() async throws {
        while true {
            switch admission {
            case .open: return
            case .closed: throw Self.unloadingError
            case .waiting(let task): await task.value
            }
        }
    }

    private func nextIdentifier() -> UInt64 {
        lastIdentifier &+= 1
        return lastIdentifier
    }

    private func issueLease(onCancel: @escaping @Sendable () -> Void) -> UInt64 {
        let id = nextIdentifier()
        leases[id] = onCancel
        syncResidency(touchLRU: true)
        return id
    }

    private func startLoad(directory: URL) -> LoadSlot {
        let id = nextIdentifier()
        residency.updateState(id: residencyID, resident: true, active: true, touchLRU: true)
        let task = Task<Void, Error> { [runtime, manifest, residency, residencyID] in
            let outcome: Result<any LocalModelSession, Error>
            do {
                try Task.checkCancellation()
                await residency.evictIdleSiblings(for: residencyID)
                try Task.checkCancellation()
                outcome = .success(try await runtime.load(modelDirectory: directory, manifest: manifest))
            } catch {
                outcome = .failure(error)
            }
            try await self.settleLoad(id: id, outcome: outcome)
        }
        let slot = LoadSlot(id: id, task: task)
        load = slot
        return slot
    }

    private func settleLoad(id: UInt64, outcome: Result<any LocalModelSession, Error>) async throws {
        guard let slot = load, slot.id == id else {
            if case .success(let stale) = outcome { await stale.unload() }
            throw CancellationError()
        }
        if slot.revoked {
            if case .success(let stale) = outcome { await stale.unload() }
            if load?.id == id { load = nil }
            syncResidency()
            throw CancellationError()
        }
        load = nil
        switch outcome {
        case .success(let loaded):
            session = loaded
            syncResidency(touchLRU: true)
            armIdleTimerIfQuiet()
        case .failure(let error):
            syncResidency()
            throw error
        }
    }

    private func raise(to level: Eviction) {
        guard var current = drain, level > current.level else { return }
        let previous = current.level
        current.level = level
        drain = current
        if previous < .warning {
            epoch &+= 1
            load?.revoked = true
        }
        if level == .critical {
            load?.task.cancel()
            let callbacks = Array(leases.values)
            for callback in callbacks { callback() }
        }
    }

    private func runDrain() async {
        while !leases.isEmpty {
            await withCheckedContinuation { leaseDrainWaiters.append($0) }
        }
        while let slot = load {
            _ = try? await slot.task.value
        }
        let current = session
        session = nil
        await current?.unload()
        drain = nil
        syncResidency()
        armIdleTimerIfQuiet()
    }

    private func syncResidency(touchLRU: Bool = false) {
        let resident = session != nil || load != nil
        let active = !leases.isEmpty || load != nil || waitingForLoad > 0 || barrierDepth > 0
        residency.updateState(id: residencyID, resident: resident, active: active, touchLRU: touchLRU)
    }

    private var isQuiet: Bool {
        leases.isEmpty && waitingForLoad == 0 && load == nil && drain == nil && barrierDepth == 0 && session != nil
    }

    private func cancelIdleTimer() {
        idleTicket &+= 1
        idleTask?.cancel()
        idleTask = nil
    }

    private func armIdleTimerIfQuiet() {
        guard isQuiet else { return }
        cancelIdleTimer()
        let ticket = idleTicket
        idleTask = Task { [weak self, sleep, idleTimeout] in
            do { try await sleep(idleTimeout) } catch { return }
            await self?.idleWake(ticket: ticket)
        }
    }

    private func idleWake(ticket: UInt64) async {
        guard ticket == idleTicket, isQuiet else {
            ignoredIdleWakes += 1
            return
        }
        idleTask = nil
        await evict(.idle)
    }
}
