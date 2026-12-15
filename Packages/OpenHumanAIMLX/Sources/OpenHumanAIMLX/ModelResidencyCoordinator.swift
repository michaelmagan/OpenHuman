import Dispatch
import Foundation
import Synchronization

protocol ResidencyParticipant: AnyObject, Sendable {
    func evictIfIdle() async -> Bool
    func evictForMemoryPressure(critical: Bool) async
}

/// Coordinates warm local model residency across providers so aggregate resident model memory stays bounded.
///
/// Each `LocalModelProvider` registers its session holder with a coordinator (defaulting to `.shared`). When a
/// cold provider starts loading and resident providers would exceed `maxWarmModels`, the coordinator evicts the
/// least-recently-used idle siblings before the new load begins. Actively running sessions are never interrupted
/// mid-inference; once they become idle while over the cap, excess idle sessions are evicted asynchronously.
public final class ModelResidencyCoordinator: Sendable {
    /// Machines below this installed memory threshold keep at most one warm local model resident at a time.
    public static let multiModelMemoryThresholdBytes: UInt64 = 48 * 1_073_741_824

    public static func defaultMaxWarmModels(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        physicalMemoryBytes >= multiModelMemoryThresholdBytes ? 2 : 1
    }

    public static let shared = ModelResidencyCoordinator()

    public let maxWarmModels: Int

    private struct Entry {
        let id: UInt64
        let manifestID: String
        weak var participant: (any ResidencyParticipant)?
        var isResident = false
        var isActive = false
        var lastUsedOrder: UInt64 = 0
    }

    private struct State {
        var nextID: UInt64 = 0
        var nextOrder: UInt64 = 0
        var entries: [UInt64: Entry] = [:]
        var trimTask: Task<Void, Never>?
        var trimRequestedAgain = false

        mutating func pruneDeallocated() {
            entries = entries.filter { $0.value.participant != nil }
        }

        mutating func advanceOrder() -> UInt64 {
            nextOrder &+= 1
            return nextOrder
        }

        func liveResidentCount() -> Int {
            entries.values.reduce(into: 0) { count, entry in
                if entry.participant != nil, entry.isResident { count += 1 }
            }
        }
    }

    private let state = Mutex(State())
    private let pressure = Mutex<DispatchSourceMemoryPressure?>(nil)

    public init(maxWarmModels: Int = ModelResidencyCoordinator.defaultMaxWarmModels()) {
        self.maxWarmModels = max(1, maxWarmModels)
    }

    deinit {
        pressure.withLock {
            $0?.cancel()
            $0 = nil
        }
        state.withLock {
            $0.trimTask?.cancel()
            $0.trimTask = nil
        }
    }

    /// Number of currently resident (loaded or loading) local model holders tracked by this coordinator.
    public var warmModelCount: Int {
        state.withLock { state in
            state.pruneDeallocated()
            return state.liveResidentCount()
        }
    }

    /// Manifest IDs of currently resident local model holders, ordered from least-recently to most-recently used.
    public var warmModelIDs: [String] {
        state.withLock { state in
            state.pruneDeallocated()
            return state.entries.values
                .filter { $0.participant != nil && $0.isResident }
                .sorted { ($0.lastUsedOrder, $0.id) < ($1.lastUsedOrder, $1.id) }
                .map(\.manifestID)
        }
    }

    /// Number of live providers currently registered with this coordinator.
    public var registeredCount: Int {
        state.withLock { state in
            state.pruneDeallocated()
            return state.entries.count
        }
    }

    /// Propagates a memory pressure event to every registered provider concurrently.
    public func handleMemoryPressure(critical: Bool = false) async {
        let targets: [any ResidencyParticipant] = state.withLock { state in
            state.pruneDeallocated()
            return state.entries.values.compactMap(\.participant)
        }
        await withTaskGroup(of: Void.self) { group in
            for target in targets {
                group.addTask {
                    await target.evictForMemoryPressure(critical: critical)
                }
            }
        }
    }

    /// Starts one shared system memory-pressure monitor for all providers attached to this coordinator.
    public func startMonitoringMemoryPressure() {
        pressure.withLock { source in
            guard source == nil else { return }
            let created = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical], queue: .global(qos: .utility))
            created.setEventHandler { [weak self] in
                guard let self else { return }
                let critical = self.pressure.withLock { $0?.data.contains(.critical) ?? false }
                Task { await self.handleMemoryPressure(critical: critical) }
            }
            created.resume()
            source = created
        }
    }

    func allocateID() -> UInt64 {
        state.withLock { state in
            state.nextID &+= 1
            return state.nextID
        }
    }

    func register(id: UInt64, participant: any ResidencyParticipant, manifestID: String) {
        state.withLock { state in
            state.pruneDeallocated()
            state.entries[id] = Entry(id: id, manifestID: manifestID, participant: participant)
        }
    }

    func unregister(_ id: UInt64) {
        state.withLock { state in
            _ = state.entries.removeValue(forKey: id)
        }
    }

    func updateState(id: UInt64, resident: Bool, active: Bool, touchLRU: Bool) {
        state.withLock { state in
            guard var entry = state.entries[id] else { return }
            entry.isResident = resident
            entry.isActive = active
            if touchLRU { entry.lastUsedOrder = state.advanceOrder() }
            state.entries[id] = entry
            if resident, !active, state.liveResidentCount() > maxWarmModels {
                scheduleTrimLocked(&state)
            }
        }
    }

    /// Evicts least-recently-used idle siblings until resident count fits within `maxWarmModels` or no idle
    /// siblings remain.
    func evictIdleSiblings(for requesterID: UInt64) async {
        var attempted = Set<UInt64>([requesterID])
        while !Task.isCancelled {
            guard let victim = nextIdleVictim(excluding: attempted) else { return }
            attempted.insert(victim.id)
            _ = await victim.participant.evictIfIdle()
        }
    }

    /// Waits for any asynchronous idle-trim pass scheduled after an active session finished over cap.
    func waitForPendingEvictions() async {
        while let task = state.withLock({ $0.trimTask }) {
            await task.value
        }
    }

    private func nextIdleVictim(excluding excluded: Set<UInt64>) -> (id: UInt64, participant: any ResidencyParticipant)? {
        state.withLock { state in
            state.pruneDeallocated()
            guard state.liveResidentCount() > maxWarmModels else { return nil }
            let candidate = state.entries.values
                .filter { entry in
                    entry.participant != nil && entry.isResident && !entry.isActive && !excluded.contains(entry.id)
                }
                .min { ($0.lastUsedOrder, $0.id) < ($1.lastUsedOrder, $1.id) }
            guard let candidate, let participant = candidate.participant else { return nil }
            return (candidate.id, participant)
        }
    }

    private func scheduleTrimLocked(_ state: inout State) {
        if state.trimTask != nil {
            state.trimRequestedAgain = true
            return
        }
        state.trimTask = Task { [weak self] in
            await self?.runTrimLoop()
        }
    }

    private func runTrimLoop() async {
        var attempted = Set<UInt64>()
        while !Task.isCancelled {
            if let victim = nextIdleVictim(excluding: attempted) {
                attempted.insert(victim.id)
                _ = await victim.participant.evictIfIdle()
                continue
            }
            let done: Bool = state.withLock { state in
                if state.trimRequestedAgain {
                    state.trimRequestedAgain = false
                    return false
                }
                state.trimTask = nil
                return true
            }
            if done { return }
            attempted.removeAll()
        }
        state.withLock { $0.trimTask = nil }
    }
}
