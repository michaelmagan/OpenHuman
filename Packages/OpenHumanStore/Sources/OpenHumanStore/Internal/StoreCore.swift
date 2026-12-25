import Foundation
import GRDB
import OpenHumanCore

public final class MailStore: Sendable {
    public let location: StoreLocation
    public let writerID: String
    let writer: any DatabaseWriter
    let readOnly: Bool
    let bumpsChangeFeed: Bool
    let runtime: StoreRuntime

    static let maxCompatLevel = 1
    static let writerCacheKiB = 16_000
    static let readerCacheKiB = 4_000

    init(location: StoreLocation, writerID: String, writer: any DatabaseWriter,
         readOnly: Bool = false, bumpsChangeFeed: Bool = false,
         changeNotificationName: String = OHIdentifiers.storeChangedNotification) {
        self.runtime = StoreRuntime(notificationName: changeNotificationName)
        self.location = location
        self.writerID = writerID
        self.writer = writer
        self.readOnly = readOnly
        self.bumpsChangeFeed = bumpsChangeFeed
    }

    public static func open(_ options: StoreOptions) throws -> MailStore {
        let location = options.location
        do {
            if !options.readOnly { try location.createDirectories() }
            var config = Configuration()
            config.readonly = options.readOnly
            config.busyMode = .timeout(5)
            config.maximumReaderCount = 6
            let readOnly = options.readOnly
            config.prepareDatabase { db in
                if !readOnly {
                    let tables = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master") ?? 0
                    // auto_vacuum only takes effect before the first table exists; reader connections are read-only and cannot set it
                    if tables == 0 { try? db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL") }
                }
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
                try db.execute(sql: "PRAGMA temp_store = MEMORY")
                // Pool readers (and every connection of a read-only store) get 4 MB; the writer keeps 16 MB
                try db.execute(sql: db.configuration.readonly ? "PRAGMA cache_size = -\(MailStore.readerCacheKiB)"
                                                              : "PRAGMA cache_size = -\(MailStore.writerCacheKiB)")
                try db.execute(sql: "PRAGMA mmap_size = 268435456")
                try db.execute(sql: "PRAGMA secure_delete = ON")
                if !readOnly { try db.execute(sql: "PRAGMA journal_size_limit = 67108864") }
            }
            if !options.readOnly { removeFullTextStatistics(at: location.databaseURL) }
            let pool = try DatabasePool(path: location.databaseURL.path, configuration: config)
            try checkCompat(pool)
            if !options.readOnly {
                try migrateIfNeeded(pool, migrator: migrator())
            }
            let writerID = UUID().uuidString
            let store = MailStore(location: location, writerID: writerID, writer: pool,
                                  readOnly: options.readOnly, bumpsChangeFeed: true,
                                  changeNotificationName: options.changeNotificationName)
            if !options.readOnly {
                let now = nowMillis()
                let kind = options.processKind.rawValue
                let version = options.appVersion
                try pool.write { db in
                    try db.execute(sql: "DELETE FROM change_feed WHERE updated_at < ?", arguments: [now - 86_400_000])
                    try db.execute(sql: """
                        INSERT INTO change_feed (writer_id, pid, kind, seq, updated_at) VALUES (?, ?, ?, 0, ?)
                        """, arguments: [writerID, Int(ProcessInfo.processInfo.processIdentifier), kind, now])
                    try db.execute(sql: """
                        INSERT OR IGNORE INTO schema_info (id, compat_level, created_by_version, created_at)
                        VALUES (1, ?, ?, ?)
                        """, arguments: [maxCompatLevel, version, now])
                }
                location.hardenFilePermissions()
                try store.reaggregateIfDerivedVersionStale()
                try store.replaceInboxesIfPlacementVersionStale()
                try store.relinkDraftThreadsIfRepairPending()
                refreshPlannerStatistics(pool)
            }
            if options.observeExternalChanges && !options.readOnly {
                store.startExternalChangeMonitor(pool: pool, pollOnly: options.pollOnly)
            }
            return store
        } catch {
            throw mapError(error)
        }
    }

    public static func openInMemoryForTesting() throws -> MailStore {
        do {
            let queue = try DatabaseQueue()
            try migrator().migrate(queue)
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO schema_info (id, compat_level, created_by_version, created_at) VALUES (1, ?, 'test', ?)
                    """, arguments: [maxCompatLevel, nowMillis()])
            }
            return MailStore(location: StoreLocation(directory: URL(fileURLWithPath: "/dev/null")),
                             writerID: UUID().uuidString, writer: queue)
        } catch {
            throw mapError(error)
        }
    }

    public func setExternalChangePollActive(_ active: Bool) {
        runtime.monitor?.setActive(active)
    }

    public func close() throws {
        runtime.flushPendingPost()
        runtime.monitor?.stop()
        runtime.monitor = nil
        do { try writer.close() } catch { throw Self.mapError(error) }
        if !readOnly && bumpsChangeFeed { location.hardenFilePermissions() }
    }

    func write<T>(countsAsActivity: Bool = true, _ body: (Database) throws -> T) throws -> T {
        if readOnly { throw StoreError.readOnly }
        do {
            let result = try writer.write { db in
                let result = try body(db)
                if self.bumpsChangeFeed {
                    try db.cached("UPDATE change_feed SET seq = seq + 1, updated_at = ? WHERE writer_id = ?")
                        .execute(arguments: [nowMillis(), self.writerID])
                }
                return result
            }
            if countsAsActivity { runtime.noteWrite() }
            if bumpsChangeFeed { runtime.scheduleChangePost() }
            return result
        } catch {
            runtime.noteError(error)
            throw Self.mapError(error)
        }
    }

    func read<T>(_ body: (Database) throws -> T) throws -> T {
        do { return try writer.read(body) } catch {
            runtime.noteError(error)
            throw Self.mapError(error)
        }
    }

    func writeOutsideTransaction<T>(_ body: (Database) throws -> T) throws -> T {
        if readOnly { throw StoreError.readOnly }
        do { return try writer.writeWithoutTransaction(body) } catch {
            runtime.noteError(error)
            throw Self.mapError(error)
        }
    }

    func bumpObservationPulse() throws {
        try writeOutsideTransaction { db in
            try db.inTransaction {
                try db.execute(sql: "UPDATE observation_pulse SET seq = seq + 1 WHERE id = 1")
                return .commit
            }
        }
    }

    static func mapError(_ error: Error) -> Error {
        if error is StoreError { return error }
        if let db = error as? DatabaseError {
            if db.resultCode == .SQLITE_BUSY || db.resultCode == .SQLITE_LOCKED { return StoreError.busy }
            return StoreError.integrity("sqlite \(db.extendedResultCode.rawValue): \(db.message ?? "")")
        }
        return error
    }

    private func startExternalChangeMonitor(pool: DatabasePool, pollOnly: Bool) {
        let me = writerID
        let monitor = ExternalChangeMonitor(
            notificationName: runtime.notificationName, pollOnly: pollOnly,
            readOthers: {
                try pool.read { db in
                    var seen: [String: Int64] = [:]
                    for row in try Row.fetchAll(db, sql: "SELECT writer_id, seq FROM change_feed WHERE writer_id <> ?",
                                                arguments: [me]) {
                        seen[row["writer_id"]] = row["seq"]
                    }
                    return seen
                }
            },
            pulse: {
                try pool.write { db in try db.execute(sql: "UPDATE observation_pulse SET seq = seq + 1 WHERE id = 1") }
            })
        runtime.monitor = monitor
        monitor.start()
    }

    // Planner statistics are an optimization: a failure (for example a busy writer in another process) never fails the open
    private static func refreshPlannerStatistics(_ pool: DatabasePool) {
        do {
            try pool.writeWithoutTransaction { db in try refreshPlannerStatistics(db) }
        } catch {
            Log(.store).error("planner statistics were not refreshed on open (\(storeLogCode(error)))")
        }
    }

    // Removes statistics an earlier build wrote for FTS5 shadow tables. Runs on its own connection before the pool
    // opens: a connection loads statistics with the schema and keeps a stale row count even after the rows are deleted.
    // The check is read-only, so an open that finds nothing to remove never waits for another process's writer.
    private static func removeFullTextStatistics(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            var config = Configuration()
            config.busyMode = .timeout(5)
            config.readonly = true
            let check = try DatabaseQueue(path: url.path, configuration: config)
            let stale = try check.read(fullTextStatisticsTables)
            try check.close()
            guard !stale.isEmpty else { return }
            config.readonly = false
            let queue = try DatabaseQueue(path: url.path, configuration: config)
            try queue.write { db in
                for table in stale {
                    try db.execute(sql: """
                        DELETE FROM \(table) WHERE tbl IN (SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'shadow')
                        """)
                }
            }
            try queue.close()
        } catch {
            Log(.store).error("full-text statistics were not checked on open (\(storeLogCode(error)))")
        }
    }

    private static func checkCompat(_ pool: DatabasePool) throws {
        let found: Int? = try pool.read { db in
            guard try db.tableExists("schema_info") else { return nil }
            return try Int.fetchOne(db, sql: "SELECT compat_level FROM schema_info WHERE id = 1")
        }
        if let found, found > maxCompatLevel {
            throw StoreError.schemaTooNew(found: found, supported: maxCompatLevel)
        }
    }

    static func migrateIfNeeded(_ pool: DatabasePool, migrator: DatabaseMigrator) throws {
        let applied: Set<String> = try pool.read { db in
            guard try db.tableExists("grdb_migrations") else { return [] }
            return try migrator.appliedIdentifiers(db)
        }
        // Only a migrator that knows a version repairs it (tests open files with older migrators)
        let known = Set(migrator.migrations)
        guard applied.isSubset(of: known) else {
            try pool.write { db in
                if try SchemaRepair.addMissingColumns(db, known: known) { try SchemaRepair.markRepaired(db) }
            }
            return
        }
        // A store that recorded another build's v4 to v6 differs from what this migrator builds for those identifiers
        let legacy = try pool.read { try SchemaRepair.isPending($0, known: known, applied: applied) }
        var migrator = migrator
        #if DEBUG
        // Why: a legacy or repaired file holds the same columns as a fresh one in another order, which GRDB's schema
        // comparison reports as a change; that is a repair to make or already made, never a schema change to erase for
        if try legacy || pool.read(SchemaRepair.wasRepaired) {
            migrator.eraseDatabaseOnSchemaChange = false
        } else {
            try backUpAndEraseIfSchemaChanged(pool, migrator: migrator)
        }
        #endif
        try migrator.migrate(pool)
        try pool.write { db in
            let added = try SchemaRepair.addMissingColumns(db, known: known)
            if legacy || added { try SchemaRepair.markRepaired(db) }
        }
        if known.contains("v6") { try pool.writeWithoutTransaction { try SchemaV6.repair($0) } }
    }

    public static func schemaChangeWouldErase(_ location: StoreLocation) -> Bool {
        #if DEBUG
        return schemaChangeWouldErase(location, migrator: migrator())
        #else
        return false
        #endif
    }

    #if DEBUG
    static func schemaChangeWouldErase(_ location: StoreLocation, migrator: DatabaseMigrator) -> Bool {
        let path = location.databaseURL.path
        guard FileManager.default.fileExists(atPath: path), let queue = try? DatabaseQueue(path: path) else { return false }
        defer { try? queue.close() }
        let answer: Bool? = try? queue.read { db -> Bool in
            guard try db.tableExists("grdb_migrations") else { return false }
            let applied = try migrator.appliedIdentifiers(db)
            guard applied.isSubset(of: Set(migrator.migrations)) else { return false }
            if try SchemaRepair.isPending(db, known: Set(migrator.migrations), applied: applied) { return false }
            if try SchemaRepair.wasRepaired(db) { return false }
            return try migrator.hasSchemaChanges(db)
        }
        return answer ?? false
    }

    // DEBUG only; must go before release, since the file then holds drafts, snoozes and pending sends that must never be erased
    @discardableResult
    static func backUpAndEraseIfSchemaChanged(_ pool: DatabasePool, migrator: DatabaseMigrator) throws -> Bool {
        let changed = try pool.read { db in
            try db.tableExists("grdb_migrations") && migrator.hasSchemaChanges(db)
        }
        guard changed else { return false }
        let path = pool.path
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let backupPath = path + ".pre-erase-" + stamp
        let backup = try DatabaseQueue(path: backupPath)
        try pool.backup(to: backup)
        try backup.close()
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupPath)
        pruneBackups(databasePath: path, keeping: 2)
        Log(.store).notice("debug build: schema v1 changed; the store was backed up (pre-erase-\(stamp)) and is erased now")
        try pool.erase()
        try pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
            try db.execute(sql: "VACUUM")
        }
        return true
    }

    private static func pruneBackups(databasePath: String, keeping: Int) {
        let url = URL(fileURLWithPath: databasePath)
        let dir = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".pre-erase-"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix(prefix) }.sorted()
        for name in names.dropLast(keeping) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
    }
    #endif

    static func migrator(sql: String = SchemaV1.sql) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        #if DEBUG
        migrator.eraseDatabaseOnSchemaChange = true
        #endif
        migrator.registerMigration("v1") { db in
            try db.execute(sql: sql)
        }
        migrator.registerMigration("v2") { db in
            try db.execute(sql: SchemaV2.sql)
        }
        migrator.registerMigration("v3") { db in
            try db.execute(sql: SchemaV3.sql)
        }
        migrator.registerMigration("v4") { db in
            try db.execute(sql: SchemaV4.sql)
        }
        // v4 to v8 are numbered in the order they landed. The iPhone branch first registered its own "v4" (queue
        // rebuild), "v5" (sync ids) and "v6" (default splits); they are now v6 to v8.
        // Why: GRDB records only identifiers, so a store that ran the old v4 to v6 skips the drafts columns of v4 and v5
        // and the new v6, and runs v7 and v8 again. v6 to v8 therefore check before they act, and `SchemaRepair` restores
        // the skipped columns and queue kinds after every migrate
        migrator.registerMigration("v5") { db in
            try db.execute(sql: SchemaV5.sql)
        }
        migrator.registerMigration("v6") { db in
            try SchemaV6.migrate(db)
        }
        migrator.registerMigration("v7") { db in
            try SchemaV7.migrate(db)
        }
        migrator.registerMigration("v8") { db in
            try SchemaV8.migrate(db)
        }
        return migrator
    }
}

func nowMillis() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }

// Log only the error kind: `Log` is public and a GRDB error can carry statement arguments (mail content)
func storeLogCode(_ error: any Error) -> String {
    if let database = error as? DatabaseError { return "sqlite \(database.extendedResultCode.rawValue)" }
    return String(describing: type(of: error))
}
