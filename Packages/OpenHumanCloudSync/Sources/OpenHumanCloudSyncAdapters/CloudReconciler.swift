import Foundation
import OpenHumanCloudSync
import OpenHumanCore
import Synchronization

public enum CloudReconcilerError: Error, Sendable, Equatable {
    /// Sync is off, the iCloud copy is being deleted, or no iCloud account is selected yet. The engine keeps the
    /// record and hands it over again once sync runs.
    case paused
}

/// Joins the adapters to the sync engine in both directions, one step at a time.
///
/// - Remote to local: the engine calls `apply` with the merged record. Before the record is written, an edit made here
///   and not yet seen by `reconcile` is handed to the engine, so the incoming record cannot overwrite it. While nothing
///   may be sent, such a record waits instead of being written over the edit.
/// - Local to remote: `reconcile` compares each adapter's snapshot with the ledger and sends the fields that changed
///   since the last agreement. It runs at launch, which also finds edits made while the app was closed, and after local
///   edits.
///
/// First contact (a record this device never agreed on): the cloud's value wins field by field. A local value is sent
/// only for a field the cloud does not have, or where the cloud holds only a seed (a value every device makes by
/// itself) and the local value is a real edit. A local value that is only a seed never fills a field the cloud lacks,
/// and a record that holds nothing but seeds never creates an item here. Nothing is sent before the service allows
/// uploads, which it does after the first complete fetch from the current iCloud account, and nothing is ever sent for
/// a record whose latest version this device could not read.
///
/// A record that disappears here is deleted in the cloud only when the user deleted it: an item that went with its
/// account (removed, or removed and added again) or with its split is forgotten here and stays in the cloud.
public final class CloudReconciler: CloudSyncLocal, Sendable {
    private struct Flags {
        var uploadsAllowed = false
        var off = false
        var deleting = false
        var resetting = false
    }

    private let adapters: [any CloudAdapter]
    private let ledger: AdapterLedger
    private let lock = AsyncLock()
    private let engine = Mutex<CloudSync?>(nil)
    private let flags = Mutex(Flags())
    /// Counts `exclusively` sections and pauses; an apply that waited across one belongs to state that is gone
    private let sections = Mutex(0)
    private let placement: @Sendable ([AccountID?]) -> Void
    private let accountInstances: @Sendable () -> [String: String]?

    /// `accountInstances` returns, per lowercased account address, a value that changes when the account is removed and
    /// added again (`MailStore.accountInstances`); nil when it cannot be read, which skips every account check that
    /// would forget or delete. `placement` recomputes thread placement for the accounts a split or rule change touched
    /// (`nil`: every account); the caller may coalesce.
    public init(adapters: [any CloudAdapter], ledger: AdapterLedger,
                accountInstances: @escaping @Sendable () -> [String: String]? = { nil },
                placement: @escaping @Sendable ([AccountID?]) -> Void = { _ in }) {
        self.adapters = adapters
        self.ledger = ledger
        self.accountInstances = accountInstances
        self.placement = placement
    }

    public var recordTypes: [CloudRecordType] { adapters.flatMap(\.recordTypes) }

    public func attach(_ engine: CloudSync) {
        self.engine.withLock { $0 = engine }
    }

    /// Off until the first complete fetch from the current iCloud account: before that nothing is sent
    public func setUploadsAllowed(_ allowed: Bool) {
        flags.withLock { $0.uploadsAllowed = allowed }
    }

    public var uploadsAllowed: Bool { flags.withLock { $0.uploadsAllowed } }

    /// While sync is off nothing is applied or sent; records the engine hands over wait in the engine
    public func setOff(_ off: Bool) {
        flags.withLock { $0.off = off }
        if off { sections.withLock { $0 += 1 } }
    }

    /// While the iCloud copy is deleted nothing is applied or sent; records the engine hands over wait in the engine
    public func setDeleting(_ deleting: Bool) {
        flags.withLock { $0.deleting = deleting }
        if deleting { sections.withLock { $0 += 1 } }
    }

    /// While the engine is stopped and reset for another iCloud account nothing is applied or sent
    public func setResetting(_ resetting: Bool) {
        flags.withLock { $0.resetting = resetting }
        if resetting { sections.withLock { $0 += 1 } }
    }

    private var isPaused: Bool {
        flags.withLock { $0.off || $0.deleting || $0.resetting } || ledger.account == nil
    }

    /// Runs `body` while no pass and no apply runs. Used to clear the ledger and reset the engine as one step. `body`
    /// must not wait for the engine's work in flight (stop the engine first): an apply in flight may be waiting here.
    @discardableResult
    public func exclusively<Value: Sendable>(_ body: @Sendable () async -> Value) async -> Value {
        await lock.acquire()
        sections.withLock { $0 += 1 }
        let result = await body()
        lock.release()
        return result
    }

    // MARK: Remote to local

    public func apply(_ change: CloudLocalChange) async throws {
        let section = sections.withLock { $0 }
        // Why: thrown, not dropped: the engine keeps the record and applies it again when sync runs. Checked before
        // waiting too, so an apply never waits on a reset that is waiting for the engine's work to end.
        guard !isPaused else { throw CloudReconcilerError.paused }
        guard let adapter = adapters.first(where: { $0.owns(change.id) }) else { return }
        await lock.acquire()
        defer { lock.release() }
        // A record handed over before a pause, a reset or a cleared ledger belongs to what is gone and is not applied
        guard !isPaused, sections.withLock({ $0 }) == section else { throw CloudReconcilerError.paused }
        let engine = self.engine.withLock { $0 }
        let instances = accountInstances()
        var fallback: [String: CloudValue]? = change.isDeleted ? nil : change.values
        var blocked: Set<CloudRecordID> = []
        if let engine {
            if let document = await engine.document(change.id) { fallback = document.isDeleted ? nil : document.values }
            blocked = await engine.unreadableRecordIDs()
        }
        try await applyIncoming(change.id, cloud: fallback, adapter: adapter, engine: engine, instances: instances,
                                blocked: blocked)
        ledger.save()
    }

    private func applyIncoming(_ id: CloudRecordID, cloud: [String: CloudValue]?, adapter: any CloudAdapter,
                               engine: CloudSync?, instances: [String: String]?, blocked: Set<CloudRecordID>) async throws {
        var entry = ledger.entry(id)
        if let current = entry, isStale(current, instances) {
            ledger.remove(id)
            entry = nil
        }
        guard let entry, entry.hasBaseline else {
            try await firstContact(id, cloud: cloud, adapter: adapter, engine: engine, instances: instances)
            return
        }
        var values = cloud
        if let engine {
            if uploadsAllowed, !blocked.contains(id) {
                if try await flushLocalEdit(id, entry: entry, adapter: adapter, engine: engine, instances: instances) {
                    if let document = await engine.document(id) { values = document.isDeleted ? nil : document.values }
                }
            } else if try await pendingLocalEdit(id, entry: entry, adapter: adapter, instances: instances) != nil {
                // Why: the edit cannot be sent yet (before the first complete fetch, or while the cloud's latest version
                // is unreadable here), and writing the record now would undo it. It waits and is tried on every pass.
                var next = entry
                next.retry = true
                ledger.set(id, next)
                return
            }
        }
        let alias = entry.alias.flatMap(AdapterLedger.id(forKey:))
        if values == nil, let alias {
            // The other device deleted its copy of an item this device keeps under another id: delete it here too;
            // the next pass sends the delete of that id
            let result = try await adapter.apply(alias, values: nil, context: makeContext(engine, seedFields: [], alias: nil))
            ledger.remove(id)
            if !result.placementAccounts.isEmpty { placement(result.placementAccounts) }
            return
        }
        try await applyRecord(id, values: values, adapter: adapter, engine: engine, instances: instances, previous: entry)
    }

    // The local state of a record that differs from the last agreement, as `.some(nil)` for a deletion the user made;
    // nil when there is nothing to send
    private func pendingLocalEdit(_ id: CloudRecordID, entry: AdapterLedger.Entry, adapter: any CloudAdapter,
                                  instances: [String: String]?) async throws -> [String: CloudValue]?? {
        guard entry.state != .ignored, !entry.values.isEmpty || entry.state == .synced else { return nil }
        if let alias = entry.alias.flatMap(AdapterLedger.id(forKey:)) {
            // Stands for a local item under another id; only that item's deletion concerns this record
            guard try await adapter.snapshot(of: alias) == nil else { return nil }
        }
        let local = try await adapter.snapshot(of: id)
        guard local != entry.values else { return nil }
        if local == nil {
            guard await deletionAllowed(id, entry: entry, adapter: adapter, instances: instances) else { return nil }
        }
        return .some(local)
    }

    // An edit that the store holds and the ledger does not is sent before a remote record is written over it.
    // True when something was sent.
    private func flushLocalEdit(_ id: CloudRecordID, entry: AdapterLedger.Entry, adapter: any CloudAdapter, engine: CloudSync,
                                instances: [String: String]?) async throws -> Bool {
        guard let pending = try await pendingLocalEdit(id, entry: entry, adapter: adapter, instances: instances) else {
            return false
        }
        try await submit(id, local: pending, last: entry.values, adapter: adapter, engine: engine)
        if let local = pending {
            var next = entry
            next.values = local
            ledger.set(id, next)
        } else {
            ledger.remove(id)
        }
        return true
    }

    private func applyRecord(_ id: CloudRecordID, values: [String: CloudValue]?, adapter: any CloudAdapter, engine: CloudSync?,
                             instances: [String: String]?, previous: AdapterLedger.Entry?) async throws {
        let previousAlias = previous?.alias.flatMap(AdapterLedger.id(forKey:))
        let seeds = await seedFields(id, values: values, adapter: adapter, engine: engine)
        let result = try await applyChecked(id, values: values, adapter: adapter, engine: engine, seedFields: seeds,
                                            alias: previousAlias)
        let email = adapter.accountEmail(of: id, values: values ?? previous?.values ?? [:]) ?? previous?.email
        let instance = email.flatMap { instances?[$0] } ?? previous?.instance
        let alias = result.alias ?? previousAlias
        switch result.outcome {
        case .applied:
            if values == nil {
                ledger.remove(id)
            } else {
                let after = try await adapter.snapshot(of: id)
                var stored = after ?? [:]
                // An item kept under another id: what the record held is what was agreed on
                if after == nil, alias != nil { stored = values ?? [:] }
                ledger.set(id, AdapterLedger.Entry(state: .synced, values: stored, email: email, instance: instance,
                                                   retry: result.retry, alias: alias))
            }
        case .deferred:
            // The last agreement stays, so a local edit or delete made meanwhile is still sent and nothing comes back
            ledger.set(id, AdapterLedger.Entry(state: .deferred, values: previous?.values ?? [:], email: email,
                                               instance: instance, alias: alias))
        case .ignored:
            ledger.set(id, AdapterLedger.Entry(state: .ignored, values: previous?.values ?? [:], email: email,
                                               instance: instance))
        }
        if !result.placementAccounts.isEmpty { placement(result.placementAccounts) }
    }

    // A record this device never agreed on. The cloud wins where it has a value; local values fill only what it lacks,
    // and replace a value the cloud holds only as a seed. The fields kept from here are sent by the next pass.
    private func firstContact(_ id: CloudRecordID, cloud: [String: CloudValue]?, adapter: any CloudAdapter, engine: CloudSync?,
                              instances: [String: String]?) async throws {
        let local = try await adapter.snapshot(of: id)
        let seed = await adapter.seedValues(for: id)
        guard let cloud else {
            // Deleted in the cloud. A local item that is only a seed goes too; one the user made or edited stays and is
            // sent again by the next pass.
            if let local, let seed, local == seed {
                let result = try await adapter.apply(id, values: nil, context: makeContext(engine, seedFields: [], alias: nil))
                if !result.placementAccounts.isEmpty { placement(result.placementAccounts) }
                return
            }
            if local != nil {
                let email = adapter.accountEmail(of: id, values: local ?? [:])
                ledger.set(id, AdapterLedger.Entry(state: .synced, values: [:], email: email,
                                                   instance: email.flatMap { instances?[$0] }))
            }
            return
        }
        let cloudSeeds = await seedFields(id, values: cloud, adapter: adapter, engine: engine)
        var merged = cloud
        var kept: [String: CloudValue?] = [:]
        if let local {
            for key in Set(local.keys).union(cloud.keys) {
                let mine = local[key]
                let theirs = cloud[key]
                if mine == theirs { continue }
                if theirs != nil {
                    // A real value in the cloud wins; a seed loses to a local edit (or a local removal of that seed)
                    guard cloudSeeds.contains(key) else { continue }
                } else if let mine, let seeded = seed?[key], seeded == mine {
                    // Why: a local value that is only the seed says nothing about what the user wants; the cloud lacks
                    // it because a device removed it, and that removal stands
                    continue
                }
                merged[key] = mine
                kept[key] = .some(theirs)
            }
        }
        let result = try await applyChecked(id, values: merged, adapter: adapter, engine: engine,
                                            seedFields: cloudSeeds.subtracting(kept.keys), alias: nil)
        let email = adapter.accountEmail(of: id, values: cloud)
        let instance = email.flatMap { instances?[$0] }
        switch result.outcome {
        case .applied:
            let after = try await adapter.snapshot(of: id)
            var agreed = after ?? (result.alias != nil ? cloud : [:])
            for (key, theirs) in kept where after?[key] == merged[key] { agreed[key] = theirs }
            ledger.set(id, AdapterLedger.Entry(state: .synced, values: agreed, email: email, instance: instance,
                                               retry: result.retry, alias: result.alias))
        case .deferred:
            ledger.set(id, AdapterLedger.Entry(state: .deferred, email: email, instance: instance))
        case .ignored:
            ledger.set(id, AdapterLedger.Entry(state: .ignored, email: email, instance: instance))
        }
        if !result.placementAccounts.isEmpty { placement(result.placementAccounts) }
    }

    // Why: a record that holds nothing but values every device makes by itself (a default split a device seeded) says
    // nothing the user did; it never creates an item here, where the user may have deleted or changed that item
    private func applyChecked(_ id: CloudRecordID, values: [String: CloudValue]?, adapter: any CloudAdapter, engine: CloudSync?,
                              seedFields: Set<String>, alias: CloudRecordID?) async throws -> ApplyResult {
        if let values, let seed = await adapter.seedValues(for: id), try await adapter.snapshot(of: id) == nil {
            let real = values.filter { $0.value != .null && !seedFields.contains($0.key) && seed[$0.key] != $0.value }
            if real.isEmpty { return ApplyResult(.ignored) }
        }
        return try await adapter.apply(id, values: values, context: makeContext(engine, seedFields: seedFields, alias: alias))
    }

    // The fields of a record that hold a seed: stamped with the earliest clock by the device that sent them. Without
    // an engine document, a field equal to its seed value counts as one.
    private func seedFields(_ id: CloudRecordID, values: [String: CloudValue]?, adapter: any CloudAdapter,
                            engine: CloudSync?) async -> Set<String> {
        guard let values else { return [] }
        if let engine, let document = await engine.document(id), !document.isDeleted {
            return Set(document.fields.filter { $0.value.hlc.millis == 0 && values[$0.key] == $0.value.value }.keys)
        }
        guard let seed = await adapter.seedValues(for: id) else { return [] }
        return Set(values.filter { seed[$0.key] == $0.value }.keys)
    }

    private func makeContext(_ engine: CloudSync?, seedFields: Set<String>, alias: CloudRecordID?) -> AdapterContext {
        let ledger = self.ledger
        return AdapterContext(engineValues: { id in
            guard let engine, let document = await engine.document(id), !document.isDeleted else { return nil }
            return document.values
        }, isKnown: { id in
            if ledger.entry(id) != nil { return true }
            guard let engine else { return false }
            return await engine.document(id) != nil
        }, seedFields: seedFields, alias: alias)
    }

    // MARK: Local to remote

    /// One pass: apply what is waiting, then send what changed here. Safe to run at any time and as often as needed.
    public func reconcile() async {
        await lock.acquire()
        defer { lock.release() }
        guard !isPaused, let engine = self.engine.withLock({ $0 }) else { return }
        let instances = accountInstances()
        forgetStaleEntries(instances)
        let known = await engine.recordIDs()
        let blocked = await engine.unreadableRecordIDs()
        for adapter in adapters {
            guard !isPaused else { break }
            await reconcileIncoming(adapter, known: known, engine: engine, instances: instances, blocked: blocked)
            // Why: read per adapter, so turning sync off or deleting the iCloud copy during a pass sends nothing more
            if uploadsAllowed, !isPaused {
                await reconcileOutgoing(adapter, engine: engine, instances: instances, blocked: blocked)
            }
        }
        ledger.save()
    }

    // Why: an account removed here (and maybe added again since) takes its items with it on this device only; what was
    // agreed for the old copy must never turn into deletes for the other devices
    private func isStale(_ entry: AdapterLedger.Entry, _ instances: [String: String]?) -> Bool {
        guard let instances, let email = entry.email else { return false }
        return instances[email] != entry.instance
    }

    private func forgetStaleEntries(_ instances: [String: String]?) {
        guard instances != nil else { return }
        for (key, entry) in ledger.entries() where isStale(entry, instances) { ledger.remove(key: key) }
    }

    // Records the engine holds that this device has not agreed on yet, has deferred, or applied without a part
    private func reconcileIncoming(_ adapter: any CloudAdapter, known: [CloudRecordID], engine: CloudSync,
                                   instances: [String: String]?, blocked: Set<CloudRecordID>) async {
        // Read once, only if a deletion nobody here agreed on needs it: most such records are not held here at all
        var held: Set<CloudRecordID>?
        for id in known where adapter.owns(id) {
            let entry = ledger.entry(id)
            let waiting = entry.map { !$0.hasBaseline || $0.state == .deferred || $0.needsRetry } ?? true
            guard waiting, let document = await engine.document(id) else { continue }
            if document.isDeleted {
                if entry?.hasBaseline == true {
                    // Only a delete that waited for a local edit to be sent first is applied here
                    guard entry?.needsRetry == true else { continue }
                } else {
                    if held == nil { held = Set(((try? await adapter.snapshot()) ?? [:]).keys) }
                    guard held?.contains(id) == true else { continue }
                }
            }
            do {
                try await applyIncoming(id, cloud: document.isDeleted ? nil : document.values, adapter: adapter, engine: engine,
                                        instances: instances, blocked: blocked)
            } catch {
                if let entry {
                    var next = entry
                    if next.state == .synced, !next.needsRetry { next.state = .deferred }
                    ledger.set(id, next)
                } else {
                    let email = adapter.accountEmail(of: id, values: document.values)
                    ledger.set(id, AdapterLedger.Entry(state: .deferred, email: email, instance: email.flatMap { instances?[$0] }))
                }
            }
        }
    }

    private func reconcileOutgoing(_ adapter: any CloudAdapter, engine: CloudSync, instances: [String: String]?,
                                   blocked: Set<CloudRecordID>) async {
        guard let snapshot = try? await adapter.snapshot() else { return }
        for (id, local) in snapshot.sorted(by: { $0.key < $1.key }) where !blocked.contains(id) {
            let entry = ledger.entry(id)
            let email = adapter.accountEmail(of: id, values: local)
            let instance = email.flatMap { instances?[$0] }
            if let entry, entry.state == .ignored, await engine.document(id) != nil {
                // Left out on purpose; the item is here anyway, so it is already in the cloud under this id
                if entry.values != local {
                    ledger.set(id, AdapterLedger.Entry(state: .ignored, values: local, email: email, instance: instance))
                }
                continue
            }
            guard let entry, entry.hasBaseline, entry.state != .ignored else {
                // Nothing agreed yet. Only a record the cloud does not hold at all is sent; one it holds is settled by
                // the first-contact merge when it is applied.
                guard entry?.hasBaseline ?? true, await engine.document(id) == nil else { continue }
                // Why: a seed is what every device makes by itself. It goes up only under a real edit, at the earliest
                // clock, so it never beats a value a person set anywhere; an untouched seed stays on this device.
                let seed = await adapter.seedValues(for: id)
                if let seed, local == seed { continue }
                do {
                    try await submit(id, local: local, last: nil, adapter: adapter, engine: engine, seed: seed,
                                     editedAt: await adapter.modifiedAt(id) ?? .distantPast)
                    ledger.set(id, AdapterLedger.Entry(state: .synced, values: local, email: email, instance: instance))
                } catch {}
                continue
            }
            guard local != entry.values else { continue }
            do {
                try await submit(id, local: local, last: entry.values, adapter: adapter, engine: engine)
                var next = entry
                next.values = local
                next.email = next.email ?? email
                next.instance = next.instance ?? instance
                ledger.set(id, next)
            } catch {
                continue
            }
        }
        for (key, entry) in ledger.entries() where entry.state != .ignored && !entry.values.isEmpty {
            guard let id = AdapterLedger.id(forKey: key), adapter.owns(id), snapshot[id] == nil, !blocked.contains(id) else {
                continue
            }
            if let alias = entry.alias.flatMap(AdapterLedger.id(forKey:)), snapshot[alias] != nil { continue }
            // Accounts cannot be read now: decide on the next pass
            if entry.email != nil, instances == nil { continue }
            if await deletionAllowed(id, entry: entry, adapter: adapter, instances: instances) {
                do {
                    try await submit(id, local: nil, last: entry.values, adapter: adapter, engine: engine)
                    ledger.remove(id)
                } catch {
                    continue
                }
            } else {
                // Went with its account or its split, or its id was renamed here: forget it here, keep it in the cloud
                ledger.remove(id)
            }
        }
    }

    private func deletionAllowed(_ id: CloudRecordID, entry: AdapterLedger.Entry, adapter: any CloudAdapter,
                                 instances: [String: String]?) async -> Bool {
        if let email = entry.email {
            guard let instances, let current = instances[email], current == entry.instance else { return false }
        }
        return await adapter.absenceMeansDeletion(id, last: entry.values)
    }

    // Sends only the fields that differ between the store and the ledger, on top of what the engine holds, so a
    // field changed by another device is not written back with an old value. `seed` is what every device starts the
    // item with; a record that is new to the engine starts from it at the earliest clock. `editedAt` dates a record new
    // to the engine (sent again after a reset) by when the item last changed here, the earliest clock when unknown.
    private func submit(_ id: CloudRecordID, local: [String: CloudValue]?, last: [String: CloudValue]?, adapter: any CloudAdapter,
                        engine: CloudSync, seed: [String: CloudValue]? = nil, editedAt: Date? = nil) async throws {
        let type = adapter.typeName(for: id)
        let existing = await engine.document(id)
        let current = existing.flatMap { $0.isDeleted ? nil : $0.values }
        guard let local else {
            if adapter.deletesByField(id) {
                // Each entry is cleared on its own clock, so an entry another device adds meanwhile survives
                var values = current ?? [:]
                for key in (last ?? [:]).keys { values[key] = nil }
                try await engine.recordLocalChange(id, type: type, values: values)
            } else {
                try await engine.recordLocalChange(id, type: type, values: nil)
            }
            return
        }
        var values = local
        if let last, let current {
            values = current
            for (key, value) in local where last[key] != value { values[key] = value }
            for key in last.keys where local[key] == nil { values[key] = nil }
        }
        values = try await adapter.prepareUpload(id, values: values, existing: current)
        try await engine.recordLocalChange(id, type: type, values: values, seed: seed, editedAt: editedAt)
    }
}
