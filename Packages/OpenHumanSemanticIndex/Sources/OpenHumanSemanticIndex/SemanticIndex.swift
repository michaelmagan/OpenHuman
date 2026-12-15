import Foundation
import OpenHumanAI
import OpenHumanCore

public actor SemanticIndex {
    public enum Location: Sendable, Hashable {
        case directory(URL)
        case inMemory
    }

    public struct Entry: Sendable, Hashable {
        public var mid: Int64
        public var account: Int64
        public var thread: Int64
        public var gmailID: String
        public var internalDate: Date
        public var source: Int
        public var digest: Data

        public init(mid: Int64, account: Int64, thread: Int64, gmailID: String, internalDate: Date, source: Int, digest: Data) {
            self.mid = mid
            self.account = account
            self.thread = thread
            self.gmailID = gmailID
            self.internalDate = internalDate
            self.source = source
            self.digest = digest
        }
    }

    public struct Hit: Sendable, Hashable {
        public var mid: Int64
        public var gmailID: String
        public var thread: Int64
        public var account: Int64
        public var score: Float
    }

    public struct Filter: Sendable, Hashable {
        public var accounts: Set<Int64>?
        public var after: Date?
        public var before: Date?
        public var allowList: Set<Int64>?
        public var limit: Int
        public var perThread: Int
        public var threshold: Float

        public init(accounts: Set<Int64>? = nil, after: Date? = nil, before: Date? = nil, allowList: Set<Int64>? = nil,
                    limit: Int = 200, perThread: Int = 3, threshold: Float = 0) {
            self.accounts = accounts
            self.after = after
            self.before = before
            self.allowList = allowList
            self.limit = limit
            self.perThread = perThread
            self.threshold = threshold
        }
    }

    public static let folderName = "Semantic"
    public static let databaseName = "semantic.sqlite"
    static let format: Int64 = 1

    /// One indexed message. The digest is kept as two words rather than a `Data` so a slot costs one heap object
    /// (the Gmail id) instead of three. `entry` rebuilds the public value on demand.
    private struct Slot {
        var mid: Int64
        var account: Int64
        var thread: Int64
        var gmailID: String
        var dateMS: Int64
        var embeddedAt: Int64
        var digest: (UInt64, UInt64)
        var source: Int32
        var crc: UInt32

        init(mid: Int64, account: Int64, thread: Int64, gmailID: String, dateMS: Int64, embeddedAt: Int64,
             digest: (UInt64, UInt64), source: Int32, crc: UInt32) {
            self.mid = mid
            self.account = account
            self.thread = thread
            self.gmailID = gmailID
            self.dateMS = dateMS
            self.embeddedAt = embeddedAt
            self.digest = digest
            self.source = source
            self.crc = crc
        }

        init(_ entry: Entry, digest: (UInt64, UInt64), crc: UInt32, embeddedAt: Int64) {
            self.init(mid: entry.mid, account: entry.account, thread: entry.thread, gmailID: entry.gmailID,
                      dateMS: SemanticIndex.ms(entry.internalDate), embeddedAt: embeddedAt, digest: digest,
                      source: Int32(truncatingIfNeeded: entry.source), crc: crc)
        }

        var entry: Entry {
            Entry(mid: mid, account: account, thread: thread, gmailID: gmailID,
                  internalDate: Date(timeIntervalSince1970: Double(dateMS) / 1000), source: Int(source),
                  digest: SemanticIndex.digestData(digest))
        }
    }

    private static let log = Log(.ai)
    static let quickCheckInterval: Int64 = 7 * 86_400_000

    public nonisolated let location: Location
    private var db: SidecarDatabase
    private var storage: SlotStorage?
    public private(set) var activeSpace: EmbeddingSpace?
    public nonisolated let openedAfterCleanShutdown: Bool
    /// Whether opening ran `PRAGMA quick_check`. It runs after an unclean shutdown and at most once a week otherwise.
    nonisolated let ranQuickCheckOnOpen: Bool
    private var reportedUnusableStorage = false
    private var table: [Slot?] = []
    private var slotByMid: [Int64: Int] = [:]
    private var freeSlots: [Int] = []
    private var cachedFailed = 0
    private var isDestroyed = false

    public init(location: Location, now: Date = Date()) throws {
        self.location = location
        let db: SidecarDatabase
        switch location {
        case .inMemory:
            db = try SidecarDatabase(path: ":memory:")
            try Self.createSchema(db)
            ranQuickCheckOnOpen = false
        case .directory(let directory):
            try Self.prepare(directory)
            let opened = try Self.openOrRecover(directory, now: now)
            db = opened.db
            ranQuickCheckOnOpen = opened.checked
        }
        self.db = db
        let meta = try Self.meta(db)
        openedAfterCleanShutdown = meta["clean_shutdown"] != "0"
        try db.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('clean_shutdown', '0'), ('format', '1')")
        let loaded = try Self.load(db, location: location, activeID: meta["active_space"])
        var byMid: [Int64: Int] = [:]
        byMid.reserveCapacity(loaded.table.count)
        for (index, slot) in loaded.table.enumerated() { if let slot { byMid[slot.mid] = index } }
        activeSpace = loaded.space
        storage = loaded.storage
        table = loaded.table
        freeSlots = loaded.free
        slotByMid = byMid
        cachedFailed = loaded.failed
    }

    public var count: Int { slotByMid.count }

    public func entry(mid: Int64) -> Entry? { slotByMid[mid].flatMap { table[$0]?.entry } }

    /// The entries for `mids` that are indexed, in one call.
    public func entries(mids: [Int64]) -> [Int64: Entry] {
        var result: [Int64: Entry] = [:]
        result.reserveCapacity(mids.count)
        for mid in mids {
            if let slot = slotByMid[mid], let entry = table[slot]?.entry { result[mid] = entry }
        }
        return result
    }

    /// The Gmail IDs for `mids` that are indexed, without allocating digest `Data` values.
    func gmailIDs(mids: [Int64]) -> [Int64: String] {
        var result: [Int64: String] = [:]
        result.reserveCapacity(mids.count)
        for mid in mids {
            if let slot = slotByMid[mid], let item = table[slot] { result[mid] = item.gmailID }
        }
        return result
    }

    /// Compact skip-check lookup for the indexer, avoiding `Entry` and `Data` allocations per message.
    func digestChecks(mids: [Int64]) -> [Int64: (gmailID: String, digest: (UInt64, UInt64))] {
        var result: [Int64: (gmailID: String, digest: (UInt64, UInt64))] = [:]
        result.reserveCapacity(mids.count)
        for mid in mids {
            if let slot = slotByMid[mid], let item = table[slot] {
                result[mid] = (item.gmailID, item.digest)
            }
        }
        return result
    }

    /// Single-hop progress snapshot for `SemanticIndexer.publish`.
    func progressSnapshot() -> (embedded: Int, bytesOnDisk: Int64, spaceID: String?, failed: Int) {
        (slotByMid.count, bytesOnDisk, activeSpace?.id, cachedFailed)
    }

    public func mids() -> [Int64] { slotByMid.keys.sorted() }

    public var bytesOnDisk: Int64 {
        guard case .directory(let directory) = location else { return 0 }
        let files = [Self.databaseName, Self.databaseName + "-wal"].map { directory.appendingPathComponent($0).path }
        let sizes = files.map { ((try? FileManager.default.attributesOfItem(atPath: $0))?[.size] as? NSNumber)?.int64Value ?? 0 }
        return sizes.reduce(0, +) + (storage?.bytesOnDisk ?? 0)
    }

    public func search(_ vector: [Float], filter: Filter) -> [Hit] {
        guard let space = activeSpace, !slotByMid.isEmpty, filter.limit > 0, filter.perThread > 0,
              let storage = usableStorage() else { return [] }
        let (query, queryScale) = Int8Quantizer.quantize(vector, dimension: space.dimension)
        guard queryScale > 0 else { return [] }
        let afterMS = filter.after.map { Int64(($0.timeIntervalSince1970 * 1000).rounded(.down)) }
        let beforeMS = filter.before.map { Int64(($0.timeIntervalSince1970 * 1000).rounded(.down)) }
        var top = TopHits(limit: filter.limit, perThread: filter.perThread)
        query.withUnsafeBufferPointer { query in
            if let allow = filter.allowList, allow.count * 4 < table.count {
                for mid in allow {
                    guard let index = slotByMid[mid], let slot = table[index] else { continue }
                    if let accounts = filter.accounts, !accounts.contains(slot.account) { continue }
                    if let afterMS, slot.dateMS < afterMS { continue }
                    if let beforeMS, slot.dateMS >= beforeMS { continue }
                    let score = Int8Quantizer.score(query: query, queryScale: queryScale, slot: storage.pointer(slot: index),
                                                    dimension: space.dimension)
                    if score >= filter.threshold {
                        top.offer(ScoredSlot(score: score, mid: slot.mid, thread: slot.thread, slot: index))
                    }
                }
            } else {
                table.withUnsafeBufferPointer { slots in
                    for index in slots.indices {
                        guard let slot = slots[index] else { continue }
                        if let accounts = filter.accounts, !accounts.contains(slot.account) { continue }
                        if let afterMS, slot.dateMS < afterMS { continue }
                        if let beforeMS, slot.dateMS >= beforeMS { continue }
                        if let allow = filter.allowList, !allow.contains(slot.mid) { continue }
                        let score = Int8Quantizer.score(query: query, queryScale: queryScale, slot: storage.pointer(slot: index),
                                                        dimension: space.dimension)
                        if score >= filter.threshold {
                            top.offer(ScoredSlot(score: score, mid: slot.mid, thread: slot.thread, slot: index))
                        }
                    }
                }
            }
        }
        return top.kept.compactMap { candidate in
            table[candidate.slot].map { Hit(mid: $0.mid, gmailID: $0.gmailID, thread: $0.thread, account: $0.account,
                                            score: candidate.score) }
        }
    }

    public func vector(mid: Int64) -> [Float]? {
        guard let space = activeSpace, let slot = slotByMid[mid], let storage = usableStorage() else { return nil }
        return Int8Quantizer.decode(storage.pointer(slot: slot), dimension: space.dimension)
    }

    public func storeEpoch() throws -> String? { try Self.meta(db)["store_epoch"] }

    public func setStoreEpoch(_ epoch: String) throws {
        try db.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('store_epoch', ?)", [.text(epoch)])
    }

    public func activate(_ space: EmbeddingSpace, probes: [[Float]], now: Date = Date()) throws {
        try checkOpen()
        if activeSpace?.id == space.id { return }
        guard space.dimension > 0, space.isConsistent else { throw SidecarError.format("space") }
        try clearSpaces()
        let descriptor = String(decoding: try JSONEncoder().encode(space), as: UTF8.self)
        let stride = Int8Quantizer.stride(dimension: space.dimension)
        let ms = Self.ms(now)
        try db.transaction {
            try db.run("INSERT OR REPLACE INTO spaces (space_id, descriptor, dimension, stride, created_at) VALUES (?, ?, ?, ?, ?)",
                       [.text(space.id), .text(descriptor), .int(Int64(space.dimension)), .int(Int64(stride)), .int(ms)])
            try db.run("INSERT OR REPLACE INTO progress (space_id, watermark_mid, embedded, failed, updated_at) VALUES (?, 0, 0, 0, ?)",
                       [.text(space.id), .int(ms)])
            try db.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('active_space', ?)", [.text(space.id)])
            try db.run("DELETE FROM pending_body")
        }
        storage = try Self.makeStorage(location, space: space)
        if case .directory(let directory) = location {
            let data = probes.flatMap { $0 }.withUnsafeBufferPointer { Data(buffer: $0) }
            let url = Self.spaceFolder(directory, space.id).appendingPathComponent("probe.f32")
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } else {
            memoryProbes = probes
        }
        activeSpace = space
        table = []
        slotByMid = [:]
        freeSlots = []
        cachedFailed = 0
    }

    private var memoryProbes: [[Float]]?

    public func probes() -> [[Float]]? {
        guard let space = activeSpace else { return nil }
        guard case .directory(let directory) = location else { return memoryProbes }
        guard let data = try? Data(contentsOf: Self.spaceFolder(directory, space.id).appendingPathComponent("probe.f32")),
              data.count == EmbeddingProbe.sentences.count * space.dimension * 4 else { return nil }
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return Swift.stride(from: 0, to: values.count, by: space.dimension).map { Array(values[$0..<$0 + space.dimension]) }
    }

    /// Relabels the active space as `space` (same vectors under a new id). Every step is undone if a later one
    /// fails: the vector file is relabelled and moved, and the new storage opened, before the database commits, so a
    /// failure leaves the old space active, on disk and in memory, and its storage stays open throughout.
    public func adopt(_ space: EmbeddingSpace) throws {
        try checkOpen()
        guard let old = activeSpace, old.id != space.id, old.dimension == space.dimension, space.isConsistent else { return }
        let descriptor = String(decoding: try JSONEncoder().encode(space), as: UTF8.self)
        guard case .directory(let directory) = location else {
            try commitAdoption(of: space, replacing: old, descriptor: descriptor)
            activeSpace = space
            return
        }
        guard let current = storage, current.isUsable else { throw SidecarError.damaged("storage") }
        let manager = FileManager.default
        let from = Self.spaceFolder(directory, old.id)
        let to = Self.spaceFolder(directory, space.id)
        var moved = false
        do {
            try current.relabel(dimension: space.dimension, spaceID: space.id)
            var isDirectory: ObjCBool = false
            if manager.fileExists(atPath: to.path, isDirectory: &isDirectory), isDirectory.boolValue {
                try manager.removeItem(at: to)
            }
            try manager.moveItem(at: from, to: to)
            moved = true
            let fresh = try Self.makeStorage(location, space: space)
            do {
                try commitAdoption(of: space, replacing: old, descriptor: descriptor)
            } catch {
                fresh.close()
                throw error
            }
            current.close()
            storage = fresh
            activeSpace = space
        } catch {
            if moved { try? manager.moveItem(at: to, to: from) }
            try? current.relabel(dimension: old.dimension, spaceID: old.id)
            throw error
        }
    }

    private func commitAdoption(of space: EmbeddingSpace, replacing old: EmbeddingSpace, descriptor: String) throws {
        try db.transaction {
            for name in ["slots", "free_slots", "progress"] {
                try db.run("UPDATE \(name) SET space_id = ? WHERE space_id = ?", [.text(space.id), .text(old.id)])
            }
            try db.run("UPDATE spaces SET space_id = ?, descriptor = ? WHERE space_id = ?",
                       [.text(space.id), .text(descriptor), .text(old.id)])
            try db.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('active_space', ?)", [.text(space.id)])
        }
    }

    public func upsert(_ items: [(entry: Entry, vector: [Float])], now: Date = Date()) throws {
        try checkOpen()
        guard let space = activeSpace, let storage else { throw SidecarError.format("no active space") }
        guard storage.isUsable else { throw SidecarError.damaged("storage") }
        guard !items.isEmpty else { return }

        // Validate every digest up front and keep only the last entry per mid so duplicate mids in one batch
        // never allocate two slots for the same message.
        var lastIndexByMid: [Int64: Int] = [:]
        lastIndexByMid.reserveCapacity(items.count)
        var allDigests: [(UInt64, UInt64)] = []
        allDigests.reserveCapacity(items.count)
        for (offset, item) in items.enumerated() {
            guard let words = Self.digestWords(item.entry.digest) else { throw SidecarError.format("digest") }
            allDigests.append(words)
            lastIndexByMid[item.entry.mid] = offset
        }

        struct Planned {
            var slot: Int
            var entry: Entry
            var vector: [Float]
            var digest: (UInt64, UInt64)
            var fromFree: Bool
            var crc: UInt32 = 0
        }

        var planned: [Planned] = []
        planned.reserveCapacity(lastIndexByMid.count)
        var takenFromFree: [Int] = []
        var nextSlot = table.count
        var maxSlot = -1
        var addedCount = 0

        for (offset, item) in items.enumerated() where lastIndexByMid[item.entry.mid] == offset {
            let slot: Int
            let fromFree: Bool
            if let existing = slotByMid[item.entry.mid] {
                slot = existing
                fromFree = false
            } else if let free = freeSlots.popLast() {
                slot = free
                fromFree = true
                takenFromFree.append(free)
                addedCount += 1
            } else {
                slot = nextSlot
                nextSlot += 1
                fromFree = false
                addedCount += 1
            }
            if slot > maxSlot { maxSlot = slot }
            planned.append(Planned(slot: slot, entry: item.entry, vector: item.vector,
                                   digest: allDigests[offset], fromFree: fromFree))
        }

        do {
            try storage.ensureCapacity(maxSlot + 1)
            planned.sort { $0.slot < $1.slot }
            let stride = storage.stride
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: planned.count * stride, alignment: 16)
            defer { buffer.deallocate() }
            for index in planned.indices {
                let slotPtr = buffer.advanced(by: index * stride)
                Int8Quantizer.encode(planned[index].vector, dimension: space.dimension, into: slotPtr)
                planned[index].crc = CRC32.checksum(UnsafeRawPointer(slotPtr), count: stride)
            }
            var runStart = 0
            while runStart < planned.count {
                var runEnd = runStart + 1
                while runEnd < planned.count && planned[runEnd].slot == planned[runEnd - 1].slot + 1 {
                    runEnd += 1
                }
                let runPtr = UnsafeRawPointer(buffer.advanced(by: runStart * stride))
                try storage.writeRun(runPtr, count: runEnd - runStart, startingAt: planned[runStart].slot)
                runStart = runEnd
            }
            try storage.sync()
            let at = Self.ms(now)
            try db.transaction {
                for row in planned {
                    let e = row.entry
                    try db.runCached("""
                        INSERT OR REPLACE INTO slots (space_id, slot, mid, chunk, gmail_message_id, account_id, tid,
                            internal_date, source, text_digest, crc32, embedded_at)
                        VALUES (?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?)
                        """, [.text(space.id), .int(Int64(row.slot)), .int(e.mid), .text(e.gmailID), .int(e.account),
                              .int(e.thread), .int(Self.ms(e.internalDate)), .int(Int64(e.source)), .blob(e.digest),
                              .int(Int64(row.crc)), .int(at)])
                    if row.fromFree {
                        try db.runCached("DELETE FROM free_slots WHERE space_id = ? AND slot = ?",
                                         [.text(space.id), .int(Int64(row.slot))])
                    }
                }
                try db.runCached("UPDATE progress SET embedded = ?, updated_at = ? WHERE space_id = ?",
                                 [.int(Int64(slotByMid.count + addedCount)), .int(at), .text(space.id)])
            }
            if nextSlot > table.count {
                table.append(contentsOf: repeatElement(nil, count: nextSlot - table.count))
            }
            for row in planned {
                table[row.slot] = Slot(row.entry, digest: row.digest, crc: row.crc, embeddedAt: at)
                slotByMid[row.entry.mid] = row.slot
            }
        } catch {
            freeSlots.append(contentsOf: takenFromFree.reversed())
            throw error
        }
    }

    public func remove(mids: [Int64]) throws {
        try checkOpen()
        guard let space = activeSpace, let storage else { return }
        guard storage.isUsable else { throw SidecarError.damaged("storage") }
        var seen = Set<Int64>()
        seen.reserveCapacity(mids.count)
        var found: [(mid: Int64, slot: Int)] = []
        found.reserveCapacity(mids.count)
        for mid in mids where seen.insert(mid).inserted {
            if let slot = slotByMid[mid] { found.append((mid: mid, slot: slot)) }
        }
        guard !found.isEmpty else { return }
        found.sort { $0.slot < $1.slot }
        var runStart = 0
        while runStart < found.count {
            var runEnd = runStart + 1
            while runEnd < found.count && found[runEnd].slot == found[runEnd - 1].slot + 1 {
                runEnd += 1
            }
            try storage.zeroRun(startingAt: found[runStart].slot, count: runEnd - runStart)
            runStart = runEnd
        }
        try storage.sync()
        try db.transaction {
            for item in found {
                try db.runCached("DELETE FROM slots WHERE space_id = ? AND slot = ?", [.text(space.id), .int(Int64(item.slot))])
                try db.runCached("INSERT OR IGNORE INTO free_slots (space_id, slot) VALUES (?, ?)",
                                 [.text(space.id), .int(Int64(item.slot))])
            }
            try db.runCached("UPDATE progress SET embedded = ? WHERE space_id = ?",
                             [.int(Int64(slotByMid.count - found.count)), .text(space.id)])
        }
        for item in found {
            table[item.slot] = nil
            slotByMid[item.mid] = nil
            freeSlots.append(item.slot)
        }
    }

    public func removeAccount(_ account: Int64) throws {
        try checkOpen()
        try remove(mids: table.compactMap { slot in slot.flatMap { $0.account == account ? $0.mid : nil } })
        try db.run("DELETE FROM pending_body WHERE account_id = ?", [.int(account)])
    }

    public func verifyRecentSlots(since: Date) throws -> [Int64] {
        guard let storage = usableStorage() else { return [] }
        let sinceMS = Self.ms(since)
        let bytes = Int8Quantizer.stride(dimension: activeSpace?.dimension ?? 0)
        var damaged: [Int64] = []
        for index in table.indices {
            guard let slot = table[index], slot.embeddedAt >= sinceMS else { continue }
            if CRC32.checksum(storage.pointer(slot: index), count: bytes) != slot.crc { damaged.append(slot.mid) }
        }
        try remove(mids: damaged)
        return damaged
    }

    public func watermark() throws -> Int64 {
        guard let space = activeSpace else { return 0 }
        return try db.rows("SELECT watermark_mid FROM progress WHERE space_id = ?", [.text(space.id)]).first?.first?.int ?? 0
    }

    public func setWatermark(_ mid: Int64, now: Date = Date()) throws {
        guard let space = activeSpace else { return }
        try db.runCached("UPDATE progress SET watermark_mid = ?, updated_at = ? WHERE space_id = ?",
                         [.int(mid), .int(Self.ms(now)), .text(space.id)])
    }

    public func failedCount() throws -> Int {
        guard activeSpace != nil else { return 0 }
        return cachedFailed
    }

    public func addFailed(_ count: Int) throws {
        guard let space = activeSpace, count > 0 else { return }
        try db.runCached("UPDATE progress SET failed = failed + ? WHERE space_id = ?", [.int(Int64(count)), .text(space.id)])
        cachedFailed += count
    }

    public func reconciledAt() throws -> Date? {
        guard let space = activeSpace,
              let value = try db.rows("SELECT reconciled_at FROM progress WHERE space_id = ?", [.text(space.id)]).first?.first,
              !value.isNull else { return nil }
        return Date(timeIntervalSince1970: Double(value.int) / 1000)
    }

    public func setReconciled(_ date: Date) throws {
        guard let space = activeSpace else { return }
        try db.runCached("UPDATE progress SET reconciled_at = ? WHERE space_id = ?", [.int(Self.ms(date)), .text(space.id)])
    }

    public func addPending(_ items: [(mid: Int64, account: Int64)], now: Date = Date()) throws {
        guard !items.isEmpty else { return }
        let at = Self.ms(now)
        try db.transaction {
            for item in items {
                try db.runCached("INSERT OR IGNORE INTO pending_body (mid, account_id, since) VALUES (?, ?, ?)",
                                 [.int(item.mid), .int(item.account), .int(at)])
            }
        }
    }

    public func pendingByAccount() throws -> [Int64: [Int64]] {
        var result: [Int64: [Int64]] = [:]
        for row in try db.rows("SELECT mid, account_id FROM pending_body ORDER BY mid") { result[row[1].int, default: []].append(row[0].int) }
        return result
    }

    public func removePending(_ mids: [Int64]) throws {
        guard !mids.isEmpty else { return }
        try db.transaction {
            for mid in mids { try db.runCached("DELETE FROM pending_body WHERE mid = ?", [.int(mid)]) }
        }
    }

    public func reset() throws {
        try checkOpen()
        try clearSpaces()
        try db.run("DELETE FROM pending_body")
        try db.run("DELETE FROM meta WHERE key IN ('active_space', 'building_space')")
        activeSpace = nil
        storage = nil
        table = []
        slotByMid = [:]
        freeSlots = []
        cachedFailed = 0
    }

    public func close() {
        guard !isDestroyed else { return }
        try? db.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('clean_shutdown', '1')")
    }

    public func destroy() throws {
        guard !isDestroyed else { return }
        isDestroyed = true
        storage?.close()
        storage = nil
        db.close()
        activeSpace = nil
        table = []
        slotByMid = [:]
        freeSlots = []
        cachedFailed = 0
        memoryProbes = nil
        if case .directory(let directory) = location, FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    public var isUsable: Bool { !isDestroyed }

    private func checkOpen() throws {
        if isDestroyed { throw SidecarError.damaged("destroyed") }
    }

    /// The storage, if it can be read. Read paths return no results instead of touching storage that lost its mapping.
    private func usableStorage() -> SlotStorage? {
        guard let storage else { return nil }
        if storage.isUsable { return storage }
        if !reportedUnusableStorage {
            reportedUnusableStorage = true
            Self.log.error("semantic index: vector storage is unavailable; semantic results are off until it reopens")
        }
        return nil
    }

    private func clearSpaces() throws {
        storage?.close()
        storage = nil
        try db.transaction {
            for name in ["slots", "free_slots", "spaces", "progress"] { try db.run("DELETE FROM \(name)") }
        }
        if case .directory(let directory) = location { Self.removeSpaceFolders(directory) }
        memoryProbes = nil
    }

    static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded(.down)) }

    static func digestWords(_ digest: Data) -> (UInt64, UInt64)? {
        digest.withUnsafeBytes { SidecarDatabase.words16($0) }
    }

    static func digestData(_ words: (UInt64, UInt64)) -> Data {
        var words = words
        return withUnsafeBytes(of: &words) { Data($0) }
    }

    static func spaceFolder(_ directory: URL, _ id: String) -> URL {
        directory.appendingPathComponent("space-\(id)", isDirectory: true)
    }

    private static func prepare(_ directory: URL) throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
    }

    private static func openOrRecover(_ directory: URL, now: Date) throws -> (db: SidecarDatabase, checked: Bool) {
        let url = directory.appendingPathComponent(databaseName)
        do {
            return try openChecked(url, now: now)
        } catch {
            let aside = directory.appendingPathComponent("semantic.damaged-\(Int(now.timeIntervalSince1970)).sqlite")
            try? FileManager.default.moveItem(at: url, to: aside)
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
            removeSpaceFolders(directory)
            return try openChecked(url, now: now)
        }
    }

    /// Opens the database and checks it. `user_version` is always read, which catches a file that is not a database.
    /// The full `quick_check` reads the whole file, so it runs only after an unclean shutdown, when no check is on
    /// record, or when the last one is a week old (or in the future).
    private static func openChecked(_ url: URL, now: Date) throws -> (db: SidecarDatabase, checked: Bool) {
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let db = try SidecarDatabase(path: url.path)
        let version = try db.rows("PRAGMA user_version").first?.first?.int ?? 0
        guard version == 0 || version == format else { throw SidecarError.damaged("format") }
        let meta = try existingMeta(db)
        let nowMS = ms(now)
        let checkedAt = meta["quick_check_at"].flatMap { Int64($0) }
        let needsCheck = meta["clean_shutdown"] != "1"
            || checkedAt.map { $0 > nowMS || $0 <= nowMS - quickCheckInterval } ?? true
        if needsCheck {
            guard try db.rows("PRAGMA quick_check").first?.first?.text == "ok" else { throw SidecarError.damaged("check") }
        }
        try db.execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA secure_delete = ON;")
        try createSchema(db)
        if needsCheck {
            try db.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('quick_check_at', ?)", [.text(String(nowMS))])
        }
        return (db, needsCheck)
    }

    private static func existingMeta(_ db: SidecarDatabase) throws -> [String: String] {
        guard try !db.rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meta'").isEmpty else { return [:] }
        return try meta(db)
    }

    private static func createSchema(_ db: SidecarDatabase) throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS spaces (
              space_id TEXT PRIMARY KEY, descriptor TEXT NOT NULL, dimension INTEGER NOT NULL, stride INTEGER NOT NULL,
              created_at INTEGER NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS slots (
              space_id TEXT NOT NULL, slot INTEGER NOT NULL, mid INTEGER NOT NULL, chunk INTEGER NOT NULL DEFAULT 0,
              gmail_message_id TEXT NOT NULL, account_id INTEGER NOT NULL, tid INTEGER NOT NULL,
              internal_date INTEGER NOT NULL, source INTEGER NOT NULL, text_digest BLOB NOT NULL, crc32 INTEGER NOT NULL,
              embedded_at INTEGER NOT NULL, PRIMARY KEY (space_id, slot)) WITHOUT ROWID;
            CREATE UNIQUE INDEX IF NOT EXISTS slots_by_mid ON slots (space_id, mid, chunk);
            CREATE TABLE IF NOT EXISTS free_slots (space_id TEXT NOT NULL, slot INTEGER NOT NULL,
              PRIMARY KEY (space_id, slot)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS pending_body (mid INTEGER PRIMARY KEY, account_id INTEGER NOT NULL, since INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS progress (
              space_id TEXT PRIMARY KEY, watermark_mid INTEGER NOT NULL DEFAULT 0, reconciled_at INTEGER,
              embedded INTEGER NOT NULL DEFAULT 0, failed INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL) WITHOUT ROWID;
            PRAGMA user_version = 1;
            """)
    }

    private static func meta(_ db: SidecarDatabase) throws -> [String: String] {
        Dictionary(try db.rows("SELECT key, value FROM meta").map { ($0[0].text, $0[1].text) }, uniquingKeysWith: { a, _ in a })
    }

    private static func makeStorage(_ location: Location, space: EmbeddingSpace) throws -> SlotStorage {
        let stride = Int8Quantizer.stride(dimension: space.dimension)
        switch location {
        case .inMemory:
            return MemorySlots(stride: stride)
        case .directory(let directory):
            let folder = spaceFolder(directory, space.id)
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            return try MappedSlotFile(url: folder.appendingPathComponent("vectors.i8"), dimension: space.dimension,
                                      stride: stride, spaceID: space.id)
        }
    }

    private static func removeSpaceFolders(_ directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("space-") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private struct Loaded {
        var space: EmbeddingSpace?
        var storage: SlotStorage?
        var table: [Slot?] = []
        var free: [Int] = []
        var failed = 0
    }

    private static func load(_ db: SidecarDatabase, location: Location, activeID: String?) throws -> Loaded {
        guard let activeID else { return Loaded() }
        guard let row = try db.rows("SELECT descriptor FROM spaces WHERE space_id = ?", [.text(activeID)]).first,
              let space = try? JSONDecoder().decode(EmbeddingSpace.self, from: Data(row[0].text.utf8)),
              space.isConsistent, space.id == activeID,
              let storage = try? makeStorage(location, space: space) else {
            try db.transaction {
                for name in ["slots", "free_slots", "spaces", "progress"] { try db.run("DELETE FROM \(name)") }
                try db.run("DELETE FROM meta WHERE key = 'active_space'")
                try db.run("DELETE FROM pending_body")
            }
            if case .directory(let directory) = location { removeSpaceFolders(directory) }
            return Loaded()
        }
        let capacity = storage.capacity
        var table: [Slot?] = []
        if let highest = try db.rows("SELECT max(slot) FROM slots WHERE space_id = ? AND chunk = 0", [.text(activeID)]).first?.first,
           !highest.isNull {
            table.reserveCapacity(Int(max(0, min(highest.int + 1, Int64(capacity)))))
        }
        try db.forEachRow("""
            SELECT slot, mid, gmail_message_id, account_id, tid, internal_date, source, text_digest, crc32, embedded_at
            FROM slots WHERE space_id = ? AND chunk = 0
            """, [.text(activeID)]) { row in
            let slot = SidecarDatabase.int(row, 0)
            guard slot >= 0, slot < Int64(capacity) else { return }
            let index = Int(slot)
            if table.count <= index { table.append(contentsOf: repeatElement(nil, count: index + 1 - table.count)) }
            // A digest that is not 16 bytes cannot be stored compactly; the slot is left free so it is embedded again.
            guard let digest = SidecarDatabase.blob16(row, 7) else { return }
            table[index] = Slot(mid: SidecarDatabase.int(row, 1), account: SidecarDatabase.int(row, 3),
                                thread: SidecarDatabase.int(row, 4), gmailID: SidecarDatabase.text(row, 2),
                                dateMS: SidecarDatabase.int(row, 5), embeddedAt: SidecarDatabase.int(row, 9), digest: digest,
                                source: Int32(truncatingIfNeeded: SidecarDatabase.int(row, 6)),
                                crc: UInt32(truncatingIfNeeded: SidecarDatabase.int(row, 8)))
        }
        var free = Set<Int>()
        var hadStaleFree = false
        try db.forEachRow("SELECT slot FROM free_slots WHERE space_id = ?", [.text(activeID)]) { row in
            let slot = Int(SidecarDatabase.int(row, 0))
            if slot >= 0, slot < table.count, table[slot] == nil {
                free.insert(slot)
            } else {
                hadStaleFree = true
            }
        }
        if hadStaleFree {
            try db.run("""
                DELETE FROM free_slots WHERE space_id = ?
                  AND (slot < 0 OR slot >= ? OR slot IN (SELECT slot FROM slots WHERE space_id = ?))
                """, [.text(activeID), .int(Int64(table.count)), .text(activeID)])
        }
        for index in table.indices where table[index] == nil { free.insert(index) }
        let failed = Int(try db.rows("SELECT failed FROM progress WHERE space_id = ?", [.text(activeID)]).first?.first?.int ?? 0)
        return Loaded(space: space, storage: storage, table: table, free: free.sorted(by: >), failed: failed)
    }
}

/// A scored candidate for `SemanticIndex.search`.
struct ScoredSlot: Equatable {
    var score: Float
    var mid: Int64
    var thread: Int64
    var slot: Int

    /// The result order: higher score first, then higher mid. Mids are unique in an index, so this is a total order.
    @inline(__always)
    func ranks(above other: ScoredSlot) -> Bool {
        score != other.score ? score > other.score : mid > other.mid
    }
}

/// Exact streaming top-k with a per-thread cap. Offering candidates in any order gives the same `kept` as sorting
/// every candidate by `ScoredSlot.ranks(above:)` and then taking them greedily, skipping a candidate whose thread
/// already has `perThread` taken, until `limit` are taken.
///
/// Why it is exact. Let G be that greedy selection over all candidates seen so far, without the limit; the answer is
/// the first `limit` items of G, and `kept` holds exactly them (sorted, with `counts` per thread). Offer `c` of
/// thread T:
/// - If `kept` is full and `c` does not rank above its last item, `c` (and any item of T it would push out of G)
///   lands after position `limit`, so the first `limit` items of G do not change.
/// - If `kept` has fewer than `perThread` items of T, every item of G that ranks above `c` is in `kept` (`kept` is a
///   prefix of G and `c` ranks above its end, or `kept` is all of G), so fewer than `perThread` items of T rank
///   above `c` and G takes it. G may now drop its last item of T, but that item is outside `kept` because `kept` has
///   fewer than `perThread` of T. So the new prefix is `kept` plus `c`, cut back to `limit`.
/// - If `kept` already has `perThread` items of T, those are all of G's items of T. When `c` ranks above the worst
///   of them, `w`, G takes `c` and drops `w`; otherwise `perThread` items of T rank above `c` and G skips it.
/// `kept` never shrinks, and an item cut from its end ranks below every item that stays, so no item outside `kept`
/// is ever needed again.
struct TopHits {
    let limit: Int
    let perThread: Int
    private(set) var kept: [ScoredSlot] = []
    private var counts: [Int64: Int] = [:]

    init(limit: Int, perThread: Int) {
        self.limit = limit
        self.perThread = perThread
        kept.reserveCapacity(min(max(limit, 0), 1_024) + 1)
    }

    mutating func offer(_ candidate: ScoredSlot) {
        guard limit > 0, perThread > 0 else { return }
        if kept.count >= limit, let last = kept.last, !candidate.ranks(above: last) { return }
        let taken = counts[candidate.thread, default: 0]
        if taken < perThread {
            kept.insert(candidate, at: insertionIndex(candidate))
            counts[candidate.thread] = taken + 1
            if kept.count > limit { release(kept.removeLast()) }
        } else {
            guard let worst = kept.lastIndex(where: { $0.thread == candidate.thread }),
                  candidate.ranks(above: kept[worst]) else { return }
            kept.remove(at: worst)
            kept.insert(candidate, at: insertionIndex(candidate))
        }
    }

    private mutating func release(_ removed: ScoredSlot) {
        let remaining = counts[removed.thread, default: 1] - 1
        counts[removed.thread] = remaining > 0 ? remaining : nil
    }

    /// The first position whose item `candidate` ranks above.
    private func insertionIndex(_ candidate: ScoredSlot) -> Int {
        var low = 0
        var high = kept.count
        while low < high {
            let middle = (low + high) / 2
            if candidate.ranks(above: kept[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
