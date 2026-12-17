import Foundation
import SQLite3

public enum CloudSyncStoreLocation: Sendable, Hashable {
    case inMemory
    case file(URL)
}

public enum CloudZoneState: String, Sendable, Hashable, CaseIterable {
    case pending, active, deletedRemotely, deletedHere

    var syncs: Bool { self == .pending || self == .active }
}

public enum CloudSidecarError: Error, Sendable, Equatable {
    case open(Int32)
    case statement(Int32)
    case newerSchema(Int64)
}

enum SQLValue: Hashable {
    case int(Int64), real(Double), text(String), blob(Data), null

    var int: Int64? { if case .int(let value) = self { return value }; return nil }
    var real: Double? { if case .real(let value) = self { return value }; return nil }
    var text: String? { if case .text(let value) = self { return value }; return nil }
    var blob: Data? { if case .blob(let value) = self { return value }; return nil }

    init(_ text: String?) { self = text.map { .text($0) } ?? .null }
    init(_ data: Data?) { self = data.map { .blob($0) } ?? .null }
    init(_ flag: Bool) { self = .int(flag ? 1 : 0) }
}

final class SQLiteConnection {
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        guard status == SQLITE_OK, handle != nil else {
            sqlite3_close_v2(handle)
            handle = nil
            throw CloudSidecarError.open(status)
        }
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        sqlite3_close_v2(handle)
    }

    var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }

    var cachedStatementCount: Int { statements.count }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw CloudSidecarError.statement(sqlite3_errcode(handle))
        }
    }

    func run(_ sql: String, _ arguments: [SQLValue] = []) throws {
        let statement = try prepare(sql, arguments)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        let status = sqlite3_step(statement)
        guard status == SQLITE_DONE || status == SQLITE_ROW else { throw CloudSidecarError.statement(status) }
    }

    func rows(_ sql: String, _ arguments: [SQLValue] = []) throws -> [[SQLValue]] {
        let statement = try prepare(sql, arguments)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        var result: [[SQLValue]] = []
        let columns = sqlite3_column_count(statement)
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw CloudSidecarError.statement(status) }
            var row: [SQLValue] = []
            row.reserveCapacity(Int(columns))
            for column in 0..<columns {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row.append(.int(sqlite3_column_int64(statement, column)))
                case SQLITE_TEXT: row.append(.text(sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    if count > 0, let bytes = sqlite3_column_blob(statement, column) {
                        row.append(.blob(Data(bytes: bytes, count: count)))
                    } else {
                        row.append(.blob(Data()))
                    }
                case SQLITE_FLOAT: row.append(.real(sqlite3_column_double(statement, column)))
                default: row.append(.null)
                }
            }
            result.append(row)
        }
        return result
    }

    private func prepare(_ sql: String, _ arguments: [SQLValue]) throws -> OpaquePointer {
        let statement: OpaquePointer
        if let cached = statements[sql] {
            statement = cached
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        } else {
            var created: OpaquePointer?
            let status = sqlite3_prepare_v2(handle, sql, -1, &created, nil)
            guard status == SQLITE_OK, let created else {
                sqlite3_finalize(created)
                throw CloudSidecarError.statement(status)
            }
            statements[sql] = created
            statement = created
        }
        for (offset, value) in arguments.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .int(let v): sqlite3_bind_int64(statement, index, v)
            case .real(let v): sqlite3_bind_double(statement, index, v)
            case .text(let v): sqlite3_bind_text(statement, index, v, -1, sqliteTransient)
            case .blob(let v) where v.isEmpty: sqlite3_bind_zeroblob(statement, index, 0)
            case .blob(let v):
                _ = v.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), sqliteTransient) }
            case .null: sqlite3_bind_null(statement, index)
            }
        }
        return statement
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum OutboxOperation: String { case save, delete }
enum OutboxState: String { case ready, waiting, blocked }
enum ParkReason: String { case key, format, type, apply, unreadable }

struct OutboxRow: Hashable {
    var id: CloudRecordID
    var hlc: HLC
    var operation: OutboxOperation
    var state: OutboxState
    var forceAsset: Bool

    var pending: CloudPendingChange { operation == .save ? .saveRecord(id) : .deleteRecord(id) }
}

struct MirrorRow: Hashable {
    var type: String
    var hlc: HLC
    var device: String
    var deleted: Bool
    var keyID: String
    var systemFields: Data?
    var digest: Data
}

struct ParkedRow {
    var id: CloudRecordID
    var reason: ParkReason
    var record: CloudRecord?
    /// Fetch passes that ended with the record still parked for this reason
    var attempts: Int = 0
    /// The stored document still has to reach the local side, though the record is parked for another reason
    var pendingApply = false

    var owesApply: Bool { reason == .apply || pendingApply }
}

struct StoredDocument: Hashable {
    var type: String
    var document: CloudDocument
}

final class CloudSyncSidecar {
    static let schemaVersion: Int64 = 2

    private let db: SQLiteConnection
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private let canonicalEncoder = CloudCanonical.makeEncoder()
    private var depth = 0

    init(location: CloudSyncStoreLocation) throws {
        switch location {
        case .inMemory:
            db = try SQLiteConnection(path: ":memory:")
        case .file(let url):
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            db = try SQLiteConnection(path: url.path)
            try db.execute("PRAGMA journal_mode=WAL")
            try db.execute("PRAGMA synchronous=NORMAL")
        }
        try migrate()
    }

    var cachedStatementCount: Int { db.cachedStatementCount }

    func encodeCanonical(_ document: CloudDocument) throws -> Data {
        try CloudCanonical.encode(document, using: canonicalEncoder)
    }

    private func migrate() throws {
        let version = try db.rows("PRAGMA user_version").first?.first?.int ?? 0
        if version > Self.schemaVersion { throw CloudSidecarError.newerSchema(version) }
        if version < 1 {
            try transaction {
                try db.execute(Self.schemaV1)
                try db.execute("PRAGMA user_version = 1")
            }
        }
        if version < 2 {
            try transaction {
                try db.execute("ALTER TABLE parked ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0")
                try db.execute("ALTER TABLE parked ADD COLUMN pending_apply INTEGER NOT NULL DEFAULT 0")
                try db.execute("PRAGMA user_version = 2")
            }
        }
    }

    private static let schemaV1 = """
        CREATE TABLE meta(key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE zones(zone TEXT PRIMARY KEY NOT NULL, state TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE records(zone TEXT NOT NULL, name TEXT NOT NULL, type TEXT NOT NULL, document BLOB NOT NULL,
            PRIMARY KEY(zone, name)) WITHOUT ROWID;
        CREATE TABLE mirror(zone TEXT NOT NULL, name TEXT NOT NULL, type TEXT NOT NULL, hlc TEXT NOT NULL,
            device TEXT NOT NULL, deleted INTEGER NOT NULL, key_id TEXT NOT NULL, system_fields BLOB, digest BLOB NOT NULL,
            PRIMARY KEY(zone, name)) WITHOUT ROWID;
        CREATE TABLE outbox(zone TEXT NOT NULL, name TEXT NOT NULL, hlc TEXT NOT NULL, operation TEXT NOT NULL,
            state TEXT NOT NULL, force_asset INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(zone, name)) WITHOUT ROWID;
        CREATE TABLE parked(zone TEXT NOT NULL, name TEXT NOT NULL, reason TEXT NOT NULL, record BLOB,
            PRIMARY KEY(zone, name)) WITHOUT ROWID;
        CREATE TABLE engine_state(id INTEGER PRIMARY KEY CHECK (id = 1), blob BLOB NOT NULL);
        CREATE TABLE log(id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, kind TEXT NOT NULL, code TEXT,
            count INTEGER NOT NULL);
        """

    func transaction(_ body: () throws -> Void) throws {
        if depth > 0 {
            let savepoint = "sp_\(depth)"
            try db.execute("SAVEPOINT \(savepoint)")
            depth += 1
            defer { depth -= 1 }
            do {
                try body()
                try db.execute("RELEASE SAVEPOINT \(savepoint)")
            } catch {
                try? db.execute("ROLLBACK TO SAVEPOINT \(savepoint)")
                try? db.execute("RELEASE SAVEPOINT \(savepoint)")
                throw error
            }
            return
        }
        try db.execute("BEGIN IMMEDIATE")
        depth = 1
        defer { depth = 0 }
        do {
            try body()
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    func meta(_ key: String) throws -> String? {
        try db.rows("SELECT value FROM meta WHERE key = ?", [.text(key)]).first?.first?.text
    }

    func setMeta(_ key: String, _ value: String?) throws {
        if let value {
            try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       [.text(key), .text(value)])
        } else {
            try db.run("DELETE FROM meta WHERE key = ?", [.text(key)])
        }
    }

    func clearMeta(prefix: String) throws {
        try db.run("DELETE FROM meta WHERE substr(key, 1, ?) = ?", [.int(Int64(prefix.utf8.count)), .text(prefix)])
    }

    func deleteAllDocuments() throws {
        try db.run("DELETE FROM records")
    }

    func zoneState(_ zone: CloudZoneID) throws -> CloudZoneState? {
        try db.rows("SELECT state FROM zones WHERE zone = ?", [.text(zone.name)]).first?.first?.text
            .flatMap(CloudZoneState.init(rawValue:))
    }

    func setZoneState(_ zone: CloudZoneID, _ state: CloudZoneState) throws {
        try db.run("INSERT INTO zones(zone, state) VALUES(?, ?) ON CONFLICT(zone) DO UPDATE SET state = excluded.state",
                   [.text(zone.name), .text(state.rawValue)])
    }

    func zones() throws -> [CloudZoneID: CloudZoneState] {
        var result: [CloudZoneID: CloudZoneState] = [:]
        for row in try db.rows("SELECT zone, state FROM zones") {
            guard let name = row[0].text, let state = row[1].text.flatMap(CloudZoneState.init(rawValue:)) else { continue }
            result[CloudZoneID(name)] = state
        }
        return result
    }

    func clearZones() throws {
        try db.run("DELETE FROM zones")
    }

    func document(_ id: CloudRecordID) throws -> StoredDocument? {
        guard let row = try db.rows("SELECT type, document FROM records WHERE zone = ? AND name = ?", key(id)).first,
              let type = row[0].text, let data = row[1].blob else { return nil }
        return StoredDocument(type: type, document: try decoder.decode(CloudDocument.self, from: data))
    }

    func putDocument(_ id: CloudRecordID, type: String, _ document: CloudDocument) throws {
        try putDocument(id, type: type, encoded: try encodeCanonical(document))
    }

    func putDocument(_ id: CloudRecordID, type: String, encoded: Data) throws {
        try db.run("""
            INSERT INTO records(zone, name, type, document) VALUES(?, ?, ?, ?)
            ON CONFLICT(zone, name) DO UPDATE SET type = excluded.type, document = excluded.document
            """, key(id) + [.text(type), .blob(encoded)])
    }

    func deleteDocument(_ id: CloudRecordID) throws {
        try db.run("DELETE FROM records WHERE zone = ? AND name = ?", key(id))
    }

    func documentIDs(in zone: CloudZoneID? = nil) throws -> [CloudRecordID] {
        let rows: [[SQLValue]]
        if let zone {
            rows = try db.rows("SELECT zone, name FROM records WHERE zone = ? ORDER BY name", [.text(zone.name)])
        } else {
            rows = try db.rows("SELECT zone, name FROM records ORDER BY zone, name")
        }
        return rows.compactMap { row in
            guard let zone = row[0].text, let name = row[1].text else { return nil }
            return CloudRecordID(zone: CloudZoneID(zone), name: name)
        }
    }

    func documentVersions(in zone: CloudZoneID? = nil) throws -> [(CloudRecordID, HLC)] {
        let rows: [[SQLValue]]
        if let zone {
            rows = try db.rows("SELECT zone, name, document FROM records WHERE zone = ? ORDER BY name", [.text(zone.name)])
        } else {
            rows = try db.rows("SELECT zone, name, document FROM records ORDER BY zone, name")
        }
        var result: [(CloudRecordID, HLC)] = []
        result.reserveCapacity(rows.count)
        for row in rows {
            guard let zoneName = row[0].text, let name = row[1].text, let data = row[2].blob,
                  let version = try decoder.decode(CloudDocument.self, from: data).version else { continue }
            result.append((CloudRecordID(zone: CloudZoneID(zoneName), name: name), version))
        }
        return result
    }

    func mirror(_ id: CloudRecordID) throws -> MirrorRow? {
        guard let row = try db.rows("""
            SELECT type, hlc, device, deleted, key_id, system_fields, digest FROM mirror WHERE zone = ? AND name = ?
            """, key(id)).first else { return nil }
        return mirrorRow(row)
    }

    func mirrorSystemFields(_ id: CloudRecordID) throws -> Data? {
        try db.rows("SELECT system_fields FROM mirror WHERE zone = ? AND name = ?", key(id)).first?.first?.blob
    }

    func putMirror(_ id: CloudRecordID, _ row: MirrorRow) throws {
        try db.run("""
            INSERT INTO mirror(zone, name, type, hlc, device, deleted, key_id, system_fields, digest)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(zone, name) DO UPDATE SET type = excluded.type, hlc = excluded.hlc, device = excluded.device,
                deleted = excluded.deleted, key_id = excluded.key_id, system_fields = excluded.system_fields,
                digest = excluded.digest
            """, key(id) + [.text(row.type), .text(row.hlc.description), .text(row.device), SQLValue(row.deleted),
                            .text(row.keyID), SQLValue(row.systemFields), .blob(row.digest)])
    }

    func deleteMirror(_ id: CloudRecordID) throws {
        try db.run("DELETE FROM mirror WHERE zone = ? AND name = ?", key(id))
    }

    func deletedMirrorRows() throws -> [(CloudRecordID, MirrorRow)] {
        try db.rows("""
            SELECT type, hlc, device, deleted, key_id, system_fields, digest, zone, name FROM mirror WHERE deleted = 1
            ORDER BY zone, name
            """).compactMap { row in
            guard let zone = row[7].text, let name = row[8].text, let mirror = mirrorRow(row) else { return nil }
            return (CloudRecordID(zone: CloudZoneID(zone), name: name), mirror)
        }
    }

    private func mirrorRow(_ row: [SQLValue]) -> MirrorRow? {
        guard let type = row[0].text, let hlc = row[1].text.flatMap(HLC.init), let device = row[2].text,
              let deleted = row[3].int, let keyID = row[4].text else { return nil }
        return MirrorRow(type: type, hlc: hlc, device: device, deleted: deleted != 0, keyID: keyID,
                         systemFields: row[5].blob, digest: row[6].blob ?? Data())
    }

    func outbox(_ id: CloudRecordID) throws -> OutboxRow? {
        try db.rows("SELECT zone, name, hlc, operation, state, force_asset FROM outbox WHERE zone = ? AND name = ?", key(id))
            .first.flatMap(outboxRow)
    }

    func putOutbox(_ row: OutboxRow) throws {
        try db.run("""
            INSERT INTO outbox(zone, name, hlc, operation, state, force_asset) VALUES(?, ?, ?, ?, ?, ?)
            ON CONFLICT(zone, name) DO UPDATE SET hlc = excluded.hlc, operation = excluded.operation,
                state = excluded.state, force_asset = excluded.force_asset
            """, key(row.id) + [.text(row.hlc.description), .text(row.operation.rawValue), .text(row.state.rawValue),
                                SQLValue(row.forceAsset)])
    }

    func deleteOutbox(_ id: CloudRecordID) throws {
        try db.run("DELETE FROM outbox WHERE zone = ? AND name = ?", key(id))
    }

    func outboxRows(state: OutboxState? = nil) throws -> [OutboxRow] {
        if let state {
            return try db.rows(
                "SELECT zone, name, hlc, operation, state, force_asset FROM outbox WHERE state = ? ORDER BY zone, name",
                [.text(state.rawValue)]
            ).compactMap(outboxRow)
        }
        return try db.rows("SELECT zone, name, hlc, operation, state, force_asset FROM outbox ORDER BY zone, name")
            .compactMap(outboxRow)
    }

    func requeueOutbox(from state: OutboxState) throws -> [OutboxRow] {
        var rows: [OutboxRow] = []
        try transaction {
            rows = try outboxRows(state: state)
            guard !rows.isEmpty else { return }
            try db.run("UPDATE outbox SET state = ? WHERE state = ?",
                       [.text(OutboxState.ready.rawValue), .text(state.rawValue)])
        }
        for index in rows.indices { rows[index].state = .ready }
        return rows
    }

    func outboxCount() throws -> Int {
        Int(try db.rows("SELECT COUNT(*) FROM outbox").first?.first?.int ?? 0)
    }

    private func outboxRow(_ row: [SQLValue]) -> OutboxRow? {
        guard let zone = row[0].text, let name = row[1].text, let hlc = row[2].text.flatMap(HLC.init),
              let operation = row[3].text.flatMap(OutboxOperation.init(rawValue:)),
              let state = row[4].text.flatMap(OutboxState.init(rawValue:)), let force = row[5].int else { return nil }
        return OutboxRow(id: CloudRecordID(zone: CloudZoneID(zone), name: name), hlc: hlc, operation: operation, state: state,
                         forceAsset: force != 0)
    }

    // Why: a pending apply is never dropped by parking the record for another reason; the row keeps that reason (and
    // its record, so it is still retried) and notes the apply in `pending_apply`
    func putParked(_ row: ParkedRow) throws {
        let record = try row.record.map { try encoder.encode($0) }
        let keepOld = "(excluded.reason = 'apply' AND parked.reason <> 'apply')"
        try db.run("""
            INSERT INTO parked(zone, name, reason, record) VALUES(?, ?, ?, ?)
            ON CONFLICT(zone, name) DO UPDATE SET
                reason = CASE WHEN \(keepOld) THEN parked.reason ELSE excluded.reason END,
                record = CASE WHEN \(keepOld) THEN parked.record ELSE excluded.record END,
                attempts = CASE WHEN \(keepOld) OR parked.reason = excluded.reason THEN parked.attempts ELSE 0 END,
                pending_apply = CASE WHEN \(keepOld) THEN 1 WHEN excluded.reason = 'apply' THEN 0
                    WHEN parked.reason = 'apply' OR parked.pending_apply <> 0 THEN 1 ELSE 0 END
            """, key(row.id) + [.text(row.reason.rawValue), SQLValue(record)])
    }

    /// Clears the pending apply of a record: drops an `.apply` row, keeps a row parked for another reason
    func clearParkedApply(_ id: CloudRecordID) throws {
        try transaction {
            try db.run("DELETE FROM parked WHERE zone = ? AND name = ? AND reason = 'apply'", key(id))
            try db.run("UPDATE parked SET pending_apply = 0 WHERE zone = ? AND name = ?", key(id))
        }
    }

    func countParkedAttempt(_ id: CloudRecordID) throws {
        try db.run("UPDATE parked SET attempts = attempts + 1 WHERE zone = ? AND name = ?", key(id))
    }

    func parked(_ id: CloudRecordID) throws -> ParkedRow? {
        try db.rows("SELECT zone, name, reason, record, attempts, pending_apply FROM parked WHERE zone = ? AND name = ?",
                    key(id)).first.flatMap(parkedRow)
    }

    func parkedReason(_ id: CloudRecordID) throws -> ParkReason? {
        try db.rows("SELECT reason FROM parked WHERE zone = ? AND name = ?", key(id)).first?.first?.text
            .flatMap(ParkReason.init(rawValue:))
    }

    func parkedCount() throws -> Int {
        Int(try db.rows("SELECT COUNT(*) FROM parked").first?.first?.int ?? 0)
    }

    func deleteParked(_ id: CloudRecordID) throws {
        try db.run("DELETE FROM parked WHERE zone = ? AND name = ?", key(id))
    }

    func parkedRows() throws -> [ParkedRow] {
        try db.rows("SELECT zone, name, reason, record, attempts, pending_apply FROM parked ORDER BY zone, name")
            .compactMap(parkedRow)
    }

    private func parkedRow(_ row: [SQLValue]) -> ParkedRow? {
        guard let zone = row[0].text, let name = row[1].text,
              let reason = row[2].text.flatMap(ParkReason.init(rawValue:)) else { return nil }
        let record = row[3].blob.flatMap { try? decoder.decode(CloudRecord.self, from: $0) }
        return ParkedRow(id: CloudRecordID(zone: CloudZoneID(zone), name: name), reason: reason, record: record,
                         attempts: Int(row[4].int ?? 0), pendingApply: (row[5].int ?? 0) != 0)
    }

    /// `keepingApplies` keeps the records whose local apply failed, so the documents they name still reach the local side
    func clearSyncState(zone: CloudZoneID?, keepingApplies: Bool = false) throws {
        if keepingApplies {
            // A record parked for another reason with an apply pending stays as a plain apply
            let update = "UPDATE parked SET reason = 'apply', record = NULL, attempts = 0, pending_apply = 0 "
                + "WHERE pending_apply <> 0"
            if let zone { try db.run(update + " AND zone = ?", [.text(zone.name)]) } else { try db.run(update) }
        }
        for table in ["outbox", "mirror", "parked"] {
            let keep = table == "parked" && keepingApplies ? " reason <> '\(ParkReason.apply.rawValue)'" : ""
            if let zone {
                try db.run("DELETE FROM \(table) WHERE zone = ?" + (keep.isEmpty ? "" : " AND" + keep), [.text(zone.name)])
            } else {
                try db.run("DELETE FROM \(table)" + (keep.isEmpty ? "" : " WHERE" + keep))
            }
        }
    }

    func engineState() throws -> Data? {
        try db.rows("SELECT blob FROM engine_state WHERE id = 1").first?.first?.blob
    }

    func setEngineState(_ data: Data?) throws {
        if let data {
            try db.run("INSERT INTO engine_state(id, blob) VALUES(1, ?) ON CONFLICT(id) DO UPDATE SET blob = excluded.blob",
                       [.blob(data)])
        } else {
            try db.run("DELETE FROM engine_state")
        }
    }

    func appendLog(_ entry: CloudDiagnostic, keep: Int) throws {
        try transaction {
            try db.run("INSERT INTO log(at, kind, code, count) VALUES(?, ?, ?, ?)",
                       [.real(entry.date.timeIntervalSince1970), .text(entry.kind.rawValue), SQLValue(entry.code),
                        .int(Int64(entry.count))])
            let cutoff = db.lastInsertRowID - Int64(max(1, keep))
            if cutoff > 0 {
                try db.run("DELETE FROM log WHERE id <= ?", [.int(cutoff)])
            }
        }
    }

    func log(limit: Int) throws -> [CloudDiagnostic] {
        let rows = try db.rows("SELECT at, kind, code, count FROM log ORDER BY id DESC LIMIT ?", [.int(Int64(max(0, limit)))])
        let entries = rows.compactMap { row -> CloudDiagnostic? in
            guard let at = row[0].real ?? row[0].int.map({ Double($0) }), let kind = row[1].text.flatMap(CloudDiagnostic.Kind.init),
                  let count = row[3].int else { return nil }
            return CloudDiagnostic(date: Date(timeIntervalSince1970: at), kind: kind, code: row[2].text, count: Int(count))
        }
        return Array(entries.reversed())
    }

    private func key(_ id: CloudRecordID) -> [SQLValue] {
        [.text(id.zone.name), .text(id.name)]
    }
}
