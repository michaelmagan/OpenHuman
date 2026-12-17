import Foundation
import OpenHumanCore

public enum CloudSyncStatus: Sendable, Hashable {
    case stopped
    case running
    case unavailable(CloudAccountStatus)
    case needsConsent(CloudAccountChange)
    case deletedElsewhere
    case deletedHere
}

public enum CloudSyncError: Error, Sendable, Hashable {
    case unknownType(String)
    case invalidTypeName
    case invalidRecordName
    case invalidDeviceID
    case typeMismatch
    case notRunning
    case zoneDeletionIncomplete
}

public actor CloudSync: CloudDatabaseDelegate {
    public struct Configuration: Sendable {
        public var deviceID: String?
        public var types: [CloudRecordType]
        public var limits: CloudLimits
        public var tombstoneRetention: TimeInterval
        public var diagnosticsLimit: Int

        public init(deviceID: String? = nil, types: [CloudRecordType], limits: CloudLimits = .standard,
                    tombstoneRetention: TimeInterval = 90 * 86_400, diagnosticsLimit: Int = 500) {
            self.deviceID = deviceID
            self.types = types
            self.limits = limits
            self.tombstoneRetention = tombstoneRetention
            self.diagnosticsLimit = diagnosticsLimit
        }
    }

    private enum Meta {
        static let device = "device"
        static let hlc = "hlc"
        static let halt = "halt"
        static let callerPrefix = "caller."
    }

    private enum Halt: String {
        case signedOut, switchedAccounts, deletedElsewhere, deletedHere

        var status: CloudSyncStatus {
            switch self {
            case .signedOut: return .needsConsent(.signOut)
            case .switchedAccounts: return .needsConsent(.switchAccounts)
            case .deletedElsewhere: return .deletedElsewhere
            case .deletedHere: return .deletedHere
            }
        }
    }

    private enum IngestOutcome {
        case applied, unchanged, skipped, unavailable, failed
        case parked(ParkReason)
    }

    public nonisolated let deviceID: String
    private let sidecar: CloudSyncSidecar
    private var keyring: CloudKeyring
    private var hlc: HLCClock
    private let clock: any OHClock
    private let local: any CloudSyncLocal
    private let makeDatabase: CloudDatabaseFactory
    private let types: [String: CloudRecordType]
    private let codec: CloudRecordCodec
    private let configuration: Configuration
    private var database: (any CloudDatabase)?
    /// Changes on every stop, reset and resume; a start that began before the change gives up its database
    private var generation = 0
    /// The generation of the start in flight, if any
    private var startingGeneration: Int?
    /// While true no record is handed to the database to send (zone changes still go)
    private var uploadsHeld = false
    private var batchLimit: Int
    private var needsRefetch = false
    private var accountStatus: CloudAccountStatus?
    private var zonesAwaitingDeletion: Set<CloudZoneID> = []

    public init(store location: CloudSyncStoreLocation, configuration: Configuration, keys: any CloudKeyStore,
                local: any CloudSyncLocal, clock: any OHClock,
                makeKey: @escaping @Sendable () -> CloudKey = { CloudKey.generate() },
                database makeDatabase: @escaping CloudDatabaseFactory) throws {
        guard configuration.types.allSatisfy(\.isValidName) else { throw CloudSyncError.invalidTypeName }
        let sidecar = try CloudSyncSidecar(location: location)
        let device: String
        if let stored = try sidecar.meta(Meta.device) {
            device = stored
        } else {
            device = configuration.deviceID ?? UUID().uuidString.lowercased()
            guard Self.isValidDevice(device) else { throw CloudSyncError.invalidDeviceID }
            try sidecar.setMeta(Meta.device, device)
        }
        self.deviceID = device
        self.sidecar = sidecar
        self.keyring = CloudKeyring(store: keys, makeKey: makeKey)
        self.hlc = HLCClock(device: device, last: try sidecar.meta(Meta.hlc).flatMap(HLC.init))
        self.clock = clock
        self.local = local
        self.makeDatabase = makeDatabase
        self.types = Dictionary(configuration.types.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        self.codec = CloudRecordCodec(inlineLimit: configuration.limits.inlinePayloadBytes)
        self.configuration = configuration
        self.batchLimit = max(1, configuration.limits.maxRecordsPerBatch)
    }

    public var status: CloudSyncStatus {
        if let halt = currentHalt { return halt.status }
        if database != nil { return .running }
        if let accountStatus, accountStatus != .available { return .unavailable(accountStatus) }
        return .stopped
    }

    @discardableResult
    public func start() async -> CloudSyncStatus {
        guard database == nil, startingGeneration != generation, currentHalt == nil else { return status }
        let mine = generation
        startingGeneration = mine
        defer { if startingGeneration == mine { startingGeneration = nil } }
        let db = makeDatabase(try? sidecar.engineState(), self)
        let account: CloudAccountStatus
        do {
            account = try await db.accountStatus()
        } catch {
            account = .couldNotDetermine
            note(.accountStatus, code: CloudError.from(error).code)
        }
        // Why: stopped (or reset) while asking for the account; that stop wins over this start
        guard mine == generation, database == nil else {
            await db.cancel()
            return status
        }
        accountStatus = account
        note(.accountStatus, code: account.rawValue)
        guard account == .available, currentHalt == nil else {
            await db.cancel()
            return status
        }
        database = db
        batchLimit = max(1, configuration.limits.maxRecordsPerBatch)
        await retryParked()
        purgeExpiredTombstones()
        await enqueueOutstanding(on: db)
        note(.started)
        return status
    }

    /// Stops the engine; a start still waiting for the account gives up when it resumes
    public func stop() async {
        generation += 1
        guard let db = database else { return }
        database = nil
        await db.cancel()
        note(.stopped)
    }

    // Why: after an account change or a deletion, only an explicit choice uploads this device's state again
    @discardableResult
    public func resume() async -> CloudSyncStatus {
        generation += 1
        let db = database
        database = nil
        if let db { await db.cancel() }
        do {
            try sidecar.transaction {
                try sidecar.setMeta(Meta.halt, nil)
                try sidecar.setEngineState(nil)
                try sidecar.clearSyncState(zone: nil, keepingApplies: true)
                try sidecar.clearZones()
                var pendingZones: Set<CloudZoneID> = []
                for (id, version) in try sidecar.documentVersions() {
                    if pendingZones.insert(id.zone).inserted { try sidecar.setZoneState(id.zone, .pending) }
                    try sidecar.putOutbox(OutboxRow(id: id, hlc: version, operation: .save, state: .ready, forceAsset: false))
                }
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
            return status
        }
        accountStatus = nil
        zonesAwaitingDeletion = []
        needsRefetch = false
        note(.resumed)
        return await start()
    }

    public func sync() async {
        await fetch()
        await send()
    }

    /// True when every change the server holds was fetched and handed on; false when the engine is not running or the
    /// fetch failed or was cut short.
    @discardableResult
    public func fetch() async -> Bool {
        guard let db = database else { return false }
        await retryParked(countingAttempt: true)
        guard isCurrent(db) else { return false }
        do {
            try await db.fetchChanges()
        } catch {
            note(.fetchFailed, code: CloudError.from(error).code)
            return false
        }
        return isCurrent(db) && currentHalt == nil
    }

    public func send() async {
        var refetchAttempts = 0
        var splitAttempts = 0
        while refetchAttempts < 3 && splitAttempts < 16 {
            guard let db = database else { return }
            do {
                try await db.sendChanges()
            } catch {
                let failure = CloudError.from(error)
                note(.sendFailed, code: failure.code)
                guard failure == .limitExceeded, batchLimit > 1 else { return }
                batchLimit = max(1, batchLimit / 2)
                splitAttempts += 1
                note(.batchSplit, count: batchLimit)
                continue
            }
            guard needsRefetch, isCurrent(db) else { return }
            needsRefetch = false
            refetchAttempts += 1
            do {
                try await db.fetchChanges()
            } catch {
                note(.fetchFailed, code: CloudError.from(error).code)
                return
            }
            await requeue(state: .waiting)
        }
    }

    public func keysChanged() async {
        await retryParked()
    }

    public func deleteCloudData(zones selected: [CloudZoneID]? = nil) async throws {
        guard let db = database else { throw CloudSyncError.notRunning }
        do {
            try await db.fetchChanges()
        } catch {
            note(.fetchFailed, code: CloudError.from(error).code)
        }
        guard isCurrent(db) else { throw CloudSyncError.notRunning }
        let known = try sidecar.zones()
        let targets = (selected ?? Array(known.keys)).sorted()
        if !targets.isEmpty {
            try sidecar.transaction {
                for zone in targets {
                    try sidecar.clearSyncState(zone: zone, keepingApplies: true)
                    try sidecar.setZoneState(zone, .deletedHere)
                }
            }
            zonesAwaitingDeletion.formUnion(targets)
            await db.addZoneChanges(targets.map { CloudPendingZoneChange.deleteZone($0) })
            do {
                try await db.sendChanges()
            } catch {
                note(.sendFailed, code: CloudError.from(error).code)
            }
            guard zonesAwaitingDeletion.isDisjoint(with: targets) else { throw CloudSyncError.zoneDeletionIncomplete }
        }
        if selected == nil {
            do {
                try keyring.deleteAll()
                note(.keysDeleted)
            } catch {
                note(.keychainFailed, code: Self.code(error))
                throw error
            }
        }
        note(.cloudDataDeleted, count: targets.count)
    }

    /// A small value the caller keeps with the engine's state, so it is wiped together with it. Keys are the caller's own.
    public func marker(_ key: String) -> String? {
        try? sidecar.meta(Meta.callerPrefix + key)
    }

    public func setMarker(_ key: String, _ value: String?) {
        do {
            try sidecar.setMeta(Meta.callerPrefix + key, value)
        } catch {
            note(.storeFailed, code: Self.code(error))
        }
    }

    // Why: what this device holds belongs to the iCloud account it was fetched from; another account must start from
    // its own records, so nothing of the previous one is uploaded into it
    /// Stops the engine and forgets every record, queued upload, zone, halt, server token and caller marker. Local data
    /// outside the engine is not touched. The next `start` fetches as a new device would.
    /// Returns false when the store could not be reset: the engine stays stopped and still holds the previous state.
    @discardableResult
    public func resetForNewAccount() async -> Bool {
        generation += 1
        let db = database
        database = nil
        if let db { await db.cancel() }
        do {
            try sidecar.transaction {
                try sidecar.setMeta(Meta.halt, nil)
                try sidecar.setEngineState(nil)
                try sidecar.clearSyncState(zone: nil)
                try sidecar.clearZones()
                try sidecar.deleteAllDocuments()
                try sidecar.clearMeta(prefix: Meta.callerPrefix)
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
            return false
        }
        accountStatus = nil
        zonesAwaitingDeletion = []
        needsRefetch = false
        note(.accountChanged, code: "reset")
        return true
    }

    /// Records that were fetched but cannot be read yet because their key has not reached this device
    public func recordsWaitingForKey() -> Int {
        ((try? sidecar.parkedRows()) ?? []).filter { $0.reason == .key }.count
    }

    /// Records the server holds in a version this device fetched but cannot read: its key has not arrived, it was
    /// written by a newer version, its payload could not be downloaded or decoded. What this device holds for such a
    /// record is not the latest, so nothing may be sent for it until a readable copy arrives.
    /// A record that stayed unreadable through `releaseAfterAttempts` fetch passes is let go: what this device holds may
    /// be sent again (never a delete). One waiting for its key, or of a newer format or type, stays held until it can be
    /// read.
    public func unreadableRecordIDs() -> Set<CloudRecordID> {
        Set(((try? sidecar.parkedRows()) ?? []).filter { row in
            switch row.reason {
            case .apply: return false
            case .key, .format, .type: return true
            case .unreadable: return row.attempts < Self.releaseAfterAttempts
            }
        }.map(\.id))
    }

    /// Fetch passes after which a record that is still unreadable stops holding back what this device sends for it
    public static let releaseAfterAttempts = 5

    /// Applies again what was stored but not yet applied locally (a refused apply, or one cut short by the app ending)
    public func retryPendingApplies() async {
        guard let rows = try? sidecar.parkedRows() else { return }
        for row in rows where row.owesApply {
            await applyLocally(row.id)
        }
    }

    /// Holds every record upload (not zone changes) until released. Used before the first complete fetch from an
    /// iCloud account: what is queued then may not be sent over records this device has not seen yet.
    public func setUploadsHeld(_ held: Bool) {
        uploadsHeld = held
    }

    // `values` is the item's full current state; nil means it was deleted. Unchanged values are ignored.
    // Why: a field in `seedFields` holds a value every device makes by itself; it is stamped with the earliest clock,
    // so any value a person set on any device wins over it in every merge, whatever order the devices send in.
    // `seed` is what every device starts the item with: a record new to the engine starts from it at the earliest clock
    // and `values` are the edits on top (a seed field missing from `values` is a removal). Values equal to the seed
    // record nothing.
    // Why: `editedAt` is when the item was last changed here. A record new to the engine (sent again after a reset, or
    // never sent) is stamped with it rather than now, so an old value sent late never beats a newer one from another
    // device. A stamp never lies after now and never falls to the seed clock.
    public func recordLocalChange(_ id: CloudRecordID, type: String, values: [String: CloudValue]?,
                                  seedFields: Set<String> = [], seed: [String: CloudValue]? = nil,
                                  editedAt: Date? = nil) async throws {
        guard types[type] != nil else { throw CloudSyncError.unknownType(type) }
        guard id.isValid else { throw CloudSyncError.invalidRecordName }
        let existing = try sidecar.document(id)
        if let existing, existing.type != type { throw CloudSyncError.typeMismatch }
        var document = existing?.document ?? CloudDocument()
        let seeded = existing == nil && seed != nil
        if seeded, let seed {
            let seedStamp = HLC(millis: 0, counter: 0, device: deviceID)
            for (key, value) in seed where value != .null { document.fields[key] = CloudField(value: value, hlc: seedStamp) }
        }
        if let values {
            let incoming = values.filter { $0.value != .null }
            let reviving = (existing == nil && !seeded) || document.isDeleted
            let changed = incoming.keys.filter { reviving || document.fields[$0]?.value != incoming[$0] }
            let removed = document.fields.filter { incoming[$0.key] == nil && $0.value.value != .null }.map(\.key)
            guard !changed.isEmpty || !removed.isEmpty else { return }
            var stamp = hlc.tick(now: clock.now)
            if existing == nil, let editedAt {
                let millis = max(1, min(HLCClock.millis(editedAt), stamp.millis))
                if millis < stamp.millis { stamp = HLC(millis: millis, counter: 0, device: deviceID) }
            }
            let seedStamp = HLC(millis: 0, counter: 0, device: deviceID)
            for key in changed {
                let atSeed = seedFields.contains(key) && (document.fields[key].map { $0.hlc <= seedStamp } ?? true)
                document.fields[key] = CloudField(value: incoming[key] ?? .null, hlc: atSeed ? seedStamp : stamp)
            }
            for key in removed { document.fields[key] = CloudField(value: .null, hlc: stamp) }
        } else {
            guard existing != nil, !document.isDeleted else { return }
            document.deletedAt = hlc.tick(now: clock.now)
        }
        guard let version = document.version else { return }
        let zoneState = try sidecar.zoneState(id.zone)
        let uploads = (zoneState?.syncs ?? true) && currentHalt == nil
        try sidecar.transaction {
            try sidecar.putDocument(id, type: type, document)
            try sidecar.setMeta(Meta.hlc, hlc.last?.description)
            if zoneState == nil { try sidecar.setZoneState(id.zone, .pending) }
            if uploads {
                let previous = try sidecar.outbox(id)
                try sidecar.putOutbox(OutboxRow(id: id, hlc: version, operation: .save,
                                                state: previous?.state == .waiting ? .waiting : .ready,
                                                forceAsset: previous?.forceAsset ?? false))
            }
        }
        guard uploads, let db = database else { return }
        if zoneState == nil { await db.addZoneChanges([.saveZone(id.zone)]) }
        await db.addRecordChanges([.saveRecord(id)])
    }

    public func document(_ id: CloudRecordID) -> CloudDocument? {
        (try? sidecar.document(id))?.document
    }

    /// Every record the engine holds a document for, including deleted ones and records for accounts this device lacks
    public func recordIDs(in zone: CloudZoneID? = nil) -> [CloudRecordID] {
        (try? sidecar.documentIDs(in: zone)) ?? []
    }

    public func zoneState(_ zone: CloudZoneID) -> CloudZoneState? {
        try? sidecar.zoneState(zone)
    }

    public func pendingUploadCount() -> Int {
        (try? sidecar.outboxCount()) ?? 0
    }

    public func waitingRecordCount() -> Int {
        (try? sidecar.parkedCount()) ?? 0
    }

    public func knownKeyIDs() -> [String] {
        keyring.keys.keys.sorted()
    }

    public func diagnostics(limit: Int = 200) -> [CloudDiagnostic] {
        (try? sidecar.log(limit: limit)) ?? []
    }

    public func nextBatch(for pending: [CloudPendingChange]) async -> CloudBatch? {
        guard database != nil, currentHalt == nil, !uploadsHeld else { return nil }
        let zones = (try? sidecar.zones()) ?? [:]
        let limit = configuration.limits.maxBatchBytes
        var batch = CloudBatch()
        var bytes = 0
        var cachedWritingKey: CloudKey?
        let ordered = pending.sorted { ($0.id, $0.isSave ? 0 : 1) < ($1.id, $1.isSave ? 0 : 1) }
        building: for change in ordered {
            if batch.saves.count + batch.deletes.count >= batchLimit { break }
            guard let row = try? sidecar.outbox(change.id), row.state == .ready, row.pending == change,
                  zones[change.id.zone]?.syncs ?? true else {
                batch.discarded.append(change)
                continue
            }
            let started = !batch.saves.isEmpty || !batch.deletes.isEmpty
            if row.operation == .delete {
                if started, bytes + 512 > limit { break }
                batch.deletes.append(change.id)
                bytes += 512
                continue
            }
            guard let stored = try? sidecar.document(change.id) else {
                try? sidecar.deleteOutbox(change.id)
                batch.discarded.append(change)
                continue
            }
            let key: CloudKey
            if let cachedWritingKey {
                key = cachedWritingKey
            } else {
                do {
                    let writing = try keyring.writingKey()
                    if writing.created { note(.keyCreated) }
                    key = writing.key
                    cachedWritingKey = key
                } catch {
                    note(.keychainFailed, code: Self.code(error))
                    break building
                }
            }
            let record: CloudRecord
            do {
                record = try codec.encode(stored.document, id: change.id, type: stored.type, key: key, writer: deviceID,
                                          systemFields: try? sidecar.mirrorSystemFields(change.id),
                                          forceAsset: row.forceAsset)
            } catch {
                note(.encodeFailed, code: Self.code(error))
                setOutboxState(change.id, .blocked)
                batch.discarded.append(change)
                continue
            }
            if started, bytes + record.estimatedBytes > limit { break }
            batch.saves.append(record)
            bytes += record.estimatedBytes
        }
        return batch.isEmpty ? nil : batch
    }

    public func handle(_ event: CloudEvent) async {
        if case .accountChange(let change) = event {
            await accountChanged(change)
            return
        }
        guard database != nil, currentHalt == nil else { return }
        switch event {
        case .stateUpdate(let data):
            try? sidecar.setEngineState(data)
        case .accountChange:
            break
        case .zonesDeleted(let deletions):
            await zonesDeleted(deletions)
        case .recordsFetched(let modified, let deleted, let unreadable):
            await recordsFetched(modified, deleted, unreadable: unreadable)
        case .zonesSent(let saved, let deleted, let failed):
            await zonesSent(saved: saved, deleted: deleted, failed: failed)
        case .recordsSent(let saved, let deleted, let failedSaves, let failedDeletes):
            await recordsSent(saved: saved, deleted: deleted, failedSaves: failedSaves, failedDeletes: failedDeletes)
        }
    }

    private func accountChanged(_ change: CloudAccountChange) async {
        note(.accountChanged, code: change.rawValue)
        guard change != .signIn else { return }
        let db = database
        database = nil
        needsRefetch = false
        zonesAwaitingDeletion = []
        // Why: nothing queued for the previous account may reach the new one
        do {
            try sidecar.transaction {
                try sidecar.clearSyncState(zone: nil, keepingApplies: true)
                try sidecar.clearZones()
                try sidecar.setEngineState(nil)
                try sidecar.setMeta(Meta.halt, (change == .signOut ? Halt.signedOut : .switchedAccounts).rawValue)
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
        }
        // Why: cancelling from inside the engine's own callback could wait on itself
        if let db { Task { await db.cancel() } }
    }

    private func zonesDeleted(_ deletions: [CloudZoneDeletion]) async {
        for deletion in deletions.sorted(by: { $0.zone < $1.zone }) {
            note(.zoneDeleted, code: deletion.reason.rawValue + "." + deletion.zone.kind)
            switch deletion.reason {
            case .deleted, .purged: markZoneDeleted(deletion.zone, here: false)
            case .encryptedDataReset: await resetZone(deletion.zone)
            }
        }
        await haltIfNoZonesLeft()
    }

    private func zonesSent(saved: [CloudZoneID], deleted: [CloudZoneID], failed: [CloudZoneFailure]) async {
        try? sidecar.transaction {
            for zone in saved where (try? sidecar.zoneState(zone)) == .pending {
                try? sidecar.setZoneState(zone, .active)
            }
            for zone in deleted { markZoneDeleted(zone, here: true) }
            for failure in failed {
                if failure.isDelete, failure.error == .zoneNotFound {
                    markZoneDeleted(failure.zone, here: true)
                    continue
                }
                note(failure.isDelete ? .zoneDeleteFailed : .zoneSaveFailed, code: failure.error.code)
            }
        }
        await haltIfNoZonesLeft()
    }

    private func markZoneDeleted(_ zone: CloudZoneID, here: Bool) {
        let previous = try? sidecar.zoneState(zone)
        let state: CloudZoneState = here || previous == .deletedHere ? .deletedHere : .deletedRemotely
        zonesAwaitingDeletion.remove(zone)
        do {
            try sidecar.transaction {
                try sidecar.clearSyncState(zone: zone)
                try sidecar.setZoneState(zone, state)
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
        }
    }

    private func resetZone(_ zone: CloudZoneID) async {
        var changes: [CloudPendingChange] = []
        do {
            try sidecar.transaction {
                try sidecar.clearSyncState(zone: zone)
                try sidecar.setZoneState(zone, .pending)
                for (id, version) in try sidecar.documentVersions(in: zone) {
                    try sidecar.putOutbox(OutboxRow(id: id, hlc: version, operation: .save, state: .ready, forceAsset: false))
                    changes.append(.saveRecord(id))
                }
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
            return
        }
        note(.zoneReset, code: zone.kind, count: changes.count)
        guard let db = database else { return }
        await db.addZoneChanges([.saveZone(zone)])
        if !changes.isEmpty { await db.addRecordChanges(changes) }
    }

    private func haltIfNoZonesLeft() async {
        guard let zones = try? sidecar.zones(), !zones.isEmpty, zones.values.allSatisfy({ !$0.syncs }) else { return }
        let halt: Halt = zones.values.contains(.deletedRemotely) ? .deletedElsewhere : .deletedHere
        do {
            try sidecar.transaction {
                try sidecar.setMeta(Meta.halt, halt.rawValue)
                try sidecar.setEngineState(nil)
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
        }
        let db = database
        database = nil
        if let db { Task { await db.cancel() } }
    }

    private func recordsFetched(_ modified: [CloudRecord], _ deleted: [CloudRecordID], unreadable: [CloudRecordID]) async {
        if !unreadable.isEmpty {
            note(.unreadableRecords, count: unreadable.count)
            // Why: the server holds a version of these records that this device could not read; until a readable copy
            // arrives, what is held here is not the latest
            for id in unreadable.sorted() where !((try? sidecar.zoneState(id.zone))?.map { !$0.syncs } ?? false) {
                try? sidecar.putParked(ParkedRow(id: id, reason: .unreadable, record: nil))
            }
        }
        var parked: [ParkReason: Int] = [:]
        var toUpload: [CloudPendingChange] = []
        var toApply: [CloudRecordID] = []
        if !modified.isEmpty {
            let sorted = modified.sorted(by: { $0.id < $1.id })
            do {
                try sidecar.transaction {
                    for record in sorted {
                        let result = ingestIntoStore(record)
                        if case .parked(let reason) = result.outcome { parked[reason, default: 0] += 1 }
                        if result.needsUpload { toUpload.append(.saveRecord(record.id)) }
                        if result.needsApply { toApply.append(record.id) }
                    }
                }
            } catch {
                note(.storeFailed, code: Self.code(error))
                toUpload.removeAll()
                toApply.removeAll()
            }
            if !toUpload.isEmpty { await database?.addRecordChanges(toUpload) }
            for id in toApply { await applyLocally(id) }
        }
        if !deleted.isEmpty {
            var resave: [CloudPendingChange] = []
            var applyDeletes: [(CloudRecordID, String, CloudDocument)] = []
            let sorted = deleted.sorted()
            do {
                try sidecar.transaction {
                    for id in sorted {
                        if let row = try? sidecar.outbox(id), row.operation == .save {
                            try? sidecar.deleteMirror(id)
                            resave.append(.saveRecord(id))
                            continue
                        }
                        let stored = try? sidecar.document(id)
                        do {
                            try sidecar.transaction {
                                try sidecar.deleteMirror(id)
                                try sidecar.deleteOutbox(id)
                                try sidecar.deleteParked(id)
                                try sidecar.deleteDocument(id)
                            }
                        } catch {
                            note(.storeFailed, code: Self.code(error))
                            continue
                        }
                        if let stored, !stored.document.isDeleted {
                            applyDeletes.append((id, stored.type, stored.document))
                        }
                    }
                }
            } catch {
                note(.storeFailed, code: Self.code(error))
                resave.removeAll()
                applyDeletes.removeAll()
            }
            if !resave.isEmpty { await database?.addRecordChanges(resave) }
            for (id, type, last) in applyDeletes {
                do {
                    try await local.apply(CloudLocalChange(id: id, type: type, values: [:], isDeleted: true))
                } catch {
                    note(.applyFailed)
                    keepDeleteForRetry(id, type: type, last: last)
                }
            }
        }
        if let count = parked[.key] { note(.waitingForKey, count: count) }
        if let count = parked[.format] { note(.unsupportedFormat, count: count) }
        if let count = parked[.type] { note(.unknownType, count: count) }
    }

    // Why: a delete the local side refused must reach it later. The record is kept as a tombstone just after its last
    // known value, so a newer copy from any device still wins over it, and its apply is retried like any other.
    private func keepDeleteForRetry(_ id: CloudRecordID, type: String, last: CloudDocument) {
        guard let version = last.version else { return }
        var tombstone = last
        tombstone.deletedAt = HLC(millis: version.millis + 1, counter: 0, device: version.device)
        do {
            try sidecar.transaction {
                try sidecar.putDocument(id, type: type, tombstone)
                try sidecar.putParked(ParkedRow(id: id, reason: .apply, record: nil))
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
        }
    }

    private func ingest(_ record: CloudRecord) async -> IngestOutcome {
        let result = ingestIntoStore(record)
        if result.needsUpload { await database?.addRecordChanges([.saveRecord(record.id)]) }
        if result.needsApply { await applyLocally(record.id) }
        return result.outcome
    }

    private func ingestIntoStore(_ record: CloudRecord) -> (outcome: IngestOutcome, needsUpload: Bool, needsApply: Bool) {
        let id = record.id
        let zoneState = try? sidecar.zoneState(id.zone)
        if let zoneState, !zoneState.syncs { return (.skipped, false, false) }
        guard let type = types[record.type] else { return (park(record, .type), false, false) }
        guard record.format <= CloudRecordCodec.currentFormat else { return (park(record, .format), false, false) }
        let key: CloudKey?
        do {
            key = try keyring.key(id: record.keyID)
        } catch {
            note(.keychainFailed, code: Self.code(error))
            return (park(record, .key), false, false)
        }
        guard let key else { return (park(record, .key), false, false) }
        let remote: CloudDocument
        do {
            remote = try codec.decode(record, key: key)
        } catch CloudCodecError.payloadUnavailable {
            _ = park(record, .unreadable)
            return (.unavailable, false, false)
        } catch {
            note(.decodeFailed, code: Self.code(error))
            _ = park(record, .unreadable)
            return (.failed, false, false)
        }
        observe(record.hlc)
        let stored = try? sidecar.document(id)
        if let stored, stored.type != record.type {
            note(.decodeFailed, code: "typeMismatch")
            _ = park(record, .unreadable)
            return (.failed, false, false)
        }
        let localDocument = stored?.document
        let merged = localDocument.map { type.merge($0, remote) } ?? remote
        let changedHere = Self.visible(merged) != Self.visible(localDocument)
        let pendingApply = (try? sidecar.parked(id))?.owesApply ?? false
        let uploads = merged != remote
        let remoteEncoded = try? sidecar.encodeCanonical(remote)
        let digest = remoteEncoded.map(CloudCanonical.digest(encoded:)) ?? Data()
        do {
            try sidecar.transaction {
                if zoneState == nil { try sidecar.setZoneState(id.zone, .active) }
                try sidecar.putMirror(id, MirrorRow(type: record.type, hlc: record.hlc, device: record.device,
                                                    deleted: record.deleted, keyID: record.keyID,
                                                    systemFields: record.systemFields, digest: digest))
                try sidecar.deleteParked(id)
                if merged != localDocument {
                    if !uploads, let remoteEncoded {
                        try sidecar.putDocument(id, type: record.type, encoded: remoteEncoded)
                    } else {
                        try sidecar.putDocument(id, type: record.type, merged)
                    }
                }
                // Why: written with the document, so an app that ends before the local apply still applies it later
                if changedHere || pendingApply { try sidecar.putParked(ParkedRow(id: id, reason: .apply, record: nil)) }
                let previous = try sidecar.outbox(id)
                if uploads, let version = merged.version {
                    try sidecar.putOutbox(OutboxRow(id: id, hlc: version, operation: .save, state: .ready,
                                                    forceAsset: previous?.forceAsset ?? false))
                } else if let previous, previous.operation == .save || !remote.isDeleted {
                    try sidecar.deleteOutbox(id)
                }
                try sidecar.setMeta(Meta.hlc, hlc.last?.description)
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
            return (.failed, false, false)
        }
        return (changedHere ? .applied : .unchanged, uploads, changedHere || pendingApply)
    }

    private func park(_ record: CloudRecord, _ reason: ParkReason) -> IngestOutcome {
        do {
            try sidecar.putParked(ParkedRow(id: record.id, reason: reason, record: record))
        } catch {
            note(.storeFailed, code: Self.code(error))
        }
        return .parked(reason)
    }

    private func observe(_ remote: HLC) {
        if remote.millis > HLCClock.millis(clock.now) + 3_600_000 { note(.clockSkew) }
        hlc.observe(remote)
    }

    // Why: re-applies if a local edit landed while the store was being written, so the store ends equal to the record.
    // The parked apply is cleared only once the local side holds the document, so an app that ends meanwhile retries it.
    private func applyLocally(_ id: CloudRecordID) async {
        for _ in 0..<3 {
            let found: StoredDocument?
            do { found = try sidecar.document(id) } catch { return }
            guard let stored = found else {
                try? sidecar.clearParkedApply(id)
                return
            }
            let change = CloudLocalChange(id: id, type: stored.type, values: stored.document.values,
                                          isDeleted: stored.document.isDeleted)
            do {
                try await local.apply(change)
            } catch {
                note(.applyFailed)
                try? sidecar.putParked(ParkedRow(id: id, reason: .apply, record: nil))
                return
            }
            if (try? sidecar.document(id)) == stored {
                try? sidecar.clearParkedApply(id)
                return
            }
        }
        // Still changing after three tries: the parked apply stays and is tried again on the next pass
        try? sidecar.putParked(ParkedRow(id: id, reason: .apply, record: nil))
    }

    // `countingAttempt` is true once per fetch pass: records still unreadable afterwards are fetched again by id and
    // counted towards `releaseAfterAttempts`
    private func retryParked(countingAttempt: Bool = false) async {
        _ = try? keyring.reload()
        guard let rows = try? sidecar.parkedRows(), !rows.isEmpty else { return }
        var resolved = 0
        for row in rows {
            if row.pendingApply { await applyLocally(row.id) }
            switch row.reason {
            case .apply:
                await applyLocally(row.id)
            case .key:
                guard let record = row.record, keyring.keys[record.keyID] != nil else { continue }
                switch await ingest(record) {
                case .applied, .unchanged: resolved += 1
                default: break
                }
            case .format, .type:
                guard let record = row.record, types[record.type] != nil,
                      record.format <= CloudRecordCodec.currentFormat else { continue }
                _ = await ingest(record)
            case .unreadable:
                // A record that could not be read is tried once more here, and fetched again by id below
                guard let record = row.record else { continue }
                _ = await ingest(record)
            }
        }
        if resolved > 0 { note(.keyArrived, count: resolved) }
        guard countingAttempt else { return }
        let waiting = rows.filter { $0.reason == .unreadable }
        let refetch = waiting.map(\.id)
        if !refetch.isEmpty, let db = database {
            do {
                try await db.fetchRecords(refetch)
            } catch {
                note(.fetchFailed, code: CloudError.from(error).code)
            }
        }
        for row in waiting where (try? sidecar.parkedReason(row.id)) == row.reason {
            try? sidecar.countParkedAttempt(row.id)
        }
    }

    private func recordsSent(saved: [CloudRecord], deleted: [CloudRecordID], failedSaves: [CloudFailure],
                             failedDeletes: [CloudFailure]) async {
        var resend: [CloudPendingChange] = []
        var zoneSaves: [CloudZoneID] = []
        var limitedSaves: [CloudRecordID] = []
        var limitedDeletes: [CloudRecordID] = []
        var conflicts = 0
        var failures: [String: Int] = [:]
        if !saved.isEmpty || !deleted.isEmpty {
            let sortedSaved = saved.sorted(by: { $0.id < $1.id })
            let sortedDeleted = deleted.sorted()
            try? sidecar.transaction {
                for record in sortedSaved {
                    if confirmSaved(record) { resend.append(.saveRecord(record.id)) }
                }
                for id in sortedDeleted {
                    if forgetDeleted(id) { resend.append(.saveRecord(id)) }
                }
            }
        }
        for failure in failedSaves.sorted(by: { $0.id < $1.id }) {
            let id = failure.id
            switch failure.error {
            case .serverRecordChanged(let server):
                conflicts += 1
                await resolveConflict(id, server: server)
            case .zoneNotFound:
                let state = try? sidecar.zoneState(id.zone)
                if state == .active {
                    note(.zoneDeleted, code: "missing." + id.zone.kind)
                    markZoneDeleted(id.zone, here: false)
                } else if state == nil || state == .pending {
                    if !zoneSaves.contains(id.zone) { zoneSaves.append(id.zone) }
                    try? sidecar.setZoneState(id.zone, .pending)
                    resend.append(.saveRecord(id))
                }
            case .userDeletedZone:
                note(.zoneDeleted, code: CloudZoneDeletionReason.purged.rawValue + "." + id.zone.kind)
                markZoneDeleted(id.zone, here: false)
            case .unknownItem:
                try? sidecar.deleteMirror(id)
                resend.append(.saveRecord(id))
            case .limitExceeded:
                limitedSaves.append(id)
            case .batchRequestFailed:
                resend.append(.saveRecord(id))
            default:
                failures[failure.error.code, default: 0] += 1
            }
        }
        if !failedDeletes.isEmpty {
            let sortedFailedDeletes = failedDeletes.sorted(by: { $0.id < $1.id })
            try? sidecar.transaction {
                for failure in sortedFailedDeletes {
                    switch failure.error {
                    case .unknownItem, .zoneNotFound:
                        if forgetDeleted(failure.id) { resend.append(.saveRecord(failure.id)) }
                    case .limitExceeded:
                        limitedDeletes.append(failure.id)
                    case .batchRequestFailed:
                        resend.append(.deleteRecord(failure.id))
                    default:
                        note(.recordDeleteFailed, code: failure.error.code)
                    }
                }
            }
        }
        resend += splitAfterLimit(saves: limitedSaves, deletes: limitedDeletes)
        if conflicts > 0 { note(.conflictMerged, count: conflicts) }
        for (code, count) in failures.sorted(by: { $0.key < $1.key }) {
            note(code == CloudError.quotaExceeded.code ? .quotaExceeded : .recordSaveFailed, code: code, count: count)
        }
        if let db = database {
            if !zoneSaves.isEmpty { await db.addZoneChanges(zoneSaves.map { CloudPendingZoneChange.saveZone($0) }) }
            if !resend.isEmpty { await db.addRecordChanges(resend) }
        }
        await haltIfNoZonesLeft()
    }

    private func confirmSaved(_ record: CloudRecord) -> Bool {
        let id = record.id
        let uploaded = try? openOwn(record)
        let current = try? sidecar.document(id)
        let digest = uploaded.flatMap { try? sidecar.encodeCanonical($0) }.map(CloudCanonical.digest(encoded:)) ?? Data()
        var resend = false
        do {
            try sidecar.transaction {
                try sidecar.putMirror(id, MirrorRow(type: record.type, hlc: record.hlc, device: record.device,
                                                    deleted: record.deleted, keyID: record.keyID,
                                                    systemFields: record.systemFields, digest: digest))
                if try sidecar.zoneState(id.zone) == .pending { try sidecar.setZoneState(id.zone, .active) }
                guard let row = try sidecar.outbox(id), row.operation == .save, row.state == .ready else { return }
                let sentCurrent: Bool
                if let uploaded, let current {
                    sentCurrent = uploaded == current.document
                } else {
                    sentCurrent = row.hlc == record.hlc
                }
                if sentCurrent { try sidecar.deleteOutbox(id) } else { resend = true }
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
        }
        return resend
    }

    private func forgetDeleted(_ id: CloudRecordID) -> Bool {
        if let row = try? sidecar.outbox(id), row.operation == .save {
            try? sidecar.deleteMirror(id)
            return row.state == .ready
        }
        do {
            try sidecar.transaction {
                try sidecar.deleteMirror(id)
                try sidecar.deleteOutbox(id)
                try sidecar.deleteParked(id)
                try sidecar.deleteDocument(id)
            }
        } catch {
            note(.storeFailed, code: Self.code(error))
        }
        return false
    }

    private func resolveConflict(_ id: CloudRecordID, server: CloudRecord?) async {
        guard let server, server.id == id else {
            waitForFetch(id)
            return
        }
        switch await ingest(server) {
        case .unavailable: waitForFetch(id)
        case .parked: setOutboxState(id, .waiting)
        case .applied, .unchanged, .skipped, .failed: break
        }
    }

    private func waitForFetch(_ id: CloudRecordID) {
        setOutboxState(id, .waiting)
        needsRefetch = true
        note(.conflictNeedsFetch)
    }

    // Why: the server can lower its limits at any time; halving converges on what it accepts
    private func splitAfterLimit(saves: [CloudRecordID], deletes: [CloudRecordID]) -> [CloudPendingChange] {
        let total = saves.count + deletes.count
        guard total > 0 else { return [] }
        if total > 1 {
            batchLimit = max(1, total / 2)
            note(.batchSplit, count: batchLimit)
            return saves.map { CloudPendingChange.saveRecord($0) } + deletes.map { CloudPendingChange.deleteRecord($0) }
        }
        guard let first = saves.first else {
            note(.recordDeleteFailed, code: CloudError.limitExceeded.code)
            return []
        }
        guard var row = try? sidecar.outbox(first) else { return [] }
        if !row.forceAsset {
            row.forceAsset = true
            try? sidecar.putOutbox(row)
            note(.payloadMovedToAsset)
            return [.saveRecord(first)]
        }
        row.state = .blocked
        try? sidecar.putOutbox(row)
        note(.recordTooLarge)
        return []
    }

    private var currentHalt: Halt? {
        (try? sidecar.meta(Meta.halt)).flatMap(Halt.init(rawValue:))
    }

    private func isCurrent(_ db: any CloudDatabase) -> Bool {
        database.map { $0 === db } ?? false
    }

    private func enqueueOutstanding(on db: any CloudDatabase) async {
        let zones = (try? sidecar.zones()) ?? [:]
        let pendingZones = zones.filter { $0.value == .pending }.keys.sorted()
        if !pendingZones.isEmpty { await db.addZoneChanges(pendingZones.map { CloudPendingZoneChange.saveZone($0) }) }
        let rows = ((try? sidecar.outboxRows(state: .ready)) ?? []).filter { zones[$0.id.zone]?.syncs ?? true }
        if !rows.isEmpty { await db.addRecordChanges(rows.map(\.pending)) }
    }

    private func requeue(state: OutboxState) async {
        guard let rows = try? sidecar.requeueOutbox(from: state), !rows.isEmpty else { return }
        await database?.addRecordChanges(rows.map(\.pending))
    }

    private func setOutboxState(_ id: CloudRecordID, _ state: OutboxState) {
        guard var row = try? sidecar.outbox(id) else { return }
        row.state = state
        try? sidecar.putOutbox(row)
    }

    private func purgeExpiredTombstones() {
        let cutoff = HLCClock.millis(clock.now.addingTimeInterval(-configuration.tombstoneRetention))
        guard let rows = try? sidecar.deletedMirrorRows() else { return }
        var count = 0
        try? sidecar.transaction {
            for (id, mirror) in rows where mirror.hlc.millis < cutoff {
                guard (try? sidecar.outbox(id)) == nil, let stored = try? sidecar.document(id), stored.document.isDeleted else {
                    continue
                }
                try? sidecar.putOutbox(OutboxRow(id: id, hlc: mirror.hlc, operation: .delete, state: .ready, forceAsset: false))
                count += 1
            }
        }
        if count > 0 { note(.tombstonesPurged, count: count) }
    }

    private func openOwn(_ record: CloudRecord) throws -> CloudDocument {
        guard let key = try keyring.key(id: record.keyID) else { throw CloudCodecError.unknownKey(record.keyID) }
        return try codec.decode(record, key: key)
    }

    private static func visible(_ document: CloudDocument?) -> [String: CloudValue]? {
        guard let document, !document.isDeleted else { return nil }
        return document.values
    }

    private func note(_ kind: CloudDiagnostic.Kind, code: String? = nil, count: Int = 1) {
        try? sidecar.appendLog(CloudDiagnostic(date: clock.now, kind: kind, code: code, count: count),
                               keep: configuration.diagnosticsLimit)
    }

    private static func code(_ error: any Error) -> String {
        switch error {
        case let error as CloudKeyStoreError: return error.code
        case let error as CloudCodecError: return error.code
        case let error as CloudError: return error.code
        case is CloudSidecarError: return "sidecar"
        case is DecodingError, is EncodingError: return "coding"
        default: return "unknown"
        }
    }

    private static func isValidDevice(_ device: String) -> Bool {
        !device.isEmpty && device.utf8.count <= 64 && device.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }
}
