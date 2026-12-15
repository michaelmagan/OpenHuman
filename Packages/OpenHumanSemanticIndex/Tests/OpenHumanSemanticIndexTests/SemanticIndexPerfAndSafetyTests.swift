import Foundation
import OpenHumanAI
import OpenHumanSemanticIndex
import Testing
@testable import OpenHumanSemanticIndex

private struct Generator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}

private let baseSeconds: Int64 = 1_790_000_000
private let day: Int64 = 86_400

private func unitVector(_ dimension: Int, _ rng: inout Generator) -> [Float] {
    EmbeddingMath.normalized((0..<dimension).map { _ in Float.random(in: -1...1, using: &rng) })
}

private func embeddingSpace(_ version: String, dimension: Int) -> EmbeddingSpace {
    EmbeddingSpace(providerID: "fake.embedding", modelVersion: version, dimension: dimension, maxInputTokens: nil)
}

private func digest(_ mid: Int64) -> Data {
    withUnsafeBytes(of: mid.littleEndian) { Data($0) } + withUnsafeBytes(of: (mid &* Int64(bitPattern: 0x9E37_79B9_7F4A_7C15)).bigEndian) { Data($0) }
}

private func makeEntry(_ mid: Int64, account: Int64 = 1, thread: Int64? = nil, seconds: Int64 = baseSeconds,
                       gmailID: String? = nil, source: Int = 2) -> SemanticIndex.Entry {
    SemanticIndex.Entry(mid: mid, account: account, thread: thread ?? mid, gmailID: gmailID ?? "g\(mid)",
                        internalDate: Date(timeIntervalSince1970: TimeInterval(seconds)), source: source, digest: digest(mid))
}

private func scratchFolder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("ohsemantic-safety-\(UUID().uuidString)", isDirectory: true) // temp-ok: callers remove the parent folder in a defer
        .appendingPathComponent(SemanticIndex.folderName, isDirectory: true)
}

/// One slot as the test sees it, used by the reference search.
private struct ModelSlot {
    var entry: SemanticIndex.Entry
    var bytes: [UInt8]
}

/// The search algorithm before bounded selection: keep every candidate, sort all of them, then take greedily.
private func referenceSearch(_ slots: [ModelSlot], query vector: [Float], dimension: Int,
                             filter: SemanticIndex.Filter) -> [SemanticIndex.Hit] {
    guard !slots.isEmpty, filter.limit > 0 else { return [] }
    let (query, queryScale) = Int8Quantizer.quantize(vector, dimension: dimension)
    guard queryScale > 0 else { return [] }
    let afterMS = filter.after.map { Int64(($0.timeIntervalSince1970 * 1000).rounded(.down)) }
    let beforeMS = filter.before.map { Int64(($0.timeIntervalSince1970 * 1000).rounded(.down)) }
    var scored: [(score: Float, entry: SemanticIndex.Entry)] = []
    query.withUnsafeBufferPointer { query in
        for slot in slots {
            let dateMS = SemanticIndex.ms(slot.entry.internalDate)
            if let accounts = filter.accounts, !accounts.contains(slot.entry.account) { continue }
            if let afterMS, dateMS < afterMS { continue }
            if let beforeMS, dateMS >= beforeMS { continue }
            if let allow = filter.allowList, !allow.contains(slot.entry.mid) { continue }
            let score = slot.bytes.withUnsafeBytes {
                Int8Quantizer.score(query: query, queryScale: queryScale, slot: $0.baseAddress!, dimension: dimension)
            }
            if score >= filter.threshold { scored.append((score, slot.entry)) }
        }
    }
    scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.entry.mid > $1.entry.mid }
    var perThread: [Int64: Int] = [:]
    var hits: [SemanticIndex.Hit] = []
    for candidate in scored {
        let entry = candidate.entry
        let taken = perThread[entry.thread, default: 0]
        guard taken < filter.perThread else { continue }
        perThread[entry.thread] = taken + 1
        hits.append(SemanticIndex.Hit(mid: entry.mid, gmailID: entry.gmailID, thread: entry.thread, account: entry.account,
                                      score: candidate.score))
        if hits.count >= filter.limit { break }
    }
    return hits
}

/// Greedy selection over a full sort, for checking `TopHits` directly.
private func referenceSelection(_ candidates: [ScoredSlot], limit: Int, perThread: Int) -> [ScoredSlot] {
    guard limit > 0 else { return [] }
    var taken: [Int64: Int] = [:]
    var result: [ScoredSlot] = []
    for candidate in candidates.sorted(by: { $0.ranks(above: $1) }) {
        let count = taken[candidate.thread, default: 0]
        guard count < perThread else { continue }
        taken[candidate.thread] = count + 1
        result.append(candidate)
        if result.count >= limit { break }
    }
    return result
}

@Suite("Semantic index performance and safety")
struct SemanticIndexPerfAndSafetyTests {
    @Test func boundedSelectionEqualsFullSortWithTies() {
        var rng = Generator(state: 11)
        for trial in 0..<300 {
            let count = Int.random(in: 0...400, using: &rng)
            var mids = Array(Int64(1)...Int64(max(1, count)))
            mids.shuffle(using: &rng)
            let threads = Int64.random(in: 1...40, using: &rng)
            let candidates = (0..<count).map { index in
                ScoredSlot(score: Float(Int.random(in: -5...20, using: &rng)) / 10, mid: mids[index],
                           thread: Int64.random(in: 0..<threads, using: &rng), slot: index)
            }
            let limit = [0, 1, 2, 7, 50, 200, 1_000][trial % 7]
            let perThread = [0, 1, 2, 3, 100][trial % 5]
            var top = TopHits(limit: limit, perThread: perThread)
            for candidate in candidates { top.offer(candidate) }
            #expect(top.kept == referenceSelection(candidates, limit: limit, perThread: perThread),
                    "trial \(trial): limit \(limit), perThread \(perThread), \(count) candidates")
        }
    }

    @Test func topKEqualsFullSortReference() async throws {
        let dimension = 16
        var rng = Generator(state: 2_026)
        let index = try SemanticIndex(location: .inMemory)
        try await index.activate(embeddingSpace("topk", dimension: dimension), probes: [])
        let pool = (0..<600).map { _ in unitVector(dimension, &rng) }
        var order = Array(Int64(1)...5_000)
        order.shuffle(using: &rng)
        var model: [Int64: ModelSlot] = [:]
        var items: [(entry: SemanticIndex.Entry, vector: [Float])] = []
        for mid in order {
            let vector = pool[Int.random(in: 0..<pool.count, using: &rng)]
            let entry = makeEntry(mid, account: 1 + mid % 3, thread: 1 + (mid &* 7_919) % 300,
                                  seconds: baseSeconds + (mid % 100) * day + mid % 7)
            items.append((entry, vector))
            model[mid] = ModelSlot(entry: entry, bytes: Int8Quantizer.encode(vector, dimension: dimension))
        }
        for start in stride(from: 0, to: items.count, by: 250) {
            try await index.upsert(Array(items[start..<min(start + 250, items.count)]))
        }
        let removed = Array(order.prefix(300))
        try await index.remove(mids: removed)
        for mid in removed { model[mid] = nil }
        let slots = Array(model.values)
        #expect(await index.count == slots.count)

        let base = Date(timeIntervalSince1970: TimeInterval(baseSeconds))
        let allow = Set(order.shuffled(using: &rng).prefix(1_500))
        let filters: [(accounts: Set<Int64>?, after: Date?, before: Date?, allow: Set<Int64>?)] = [
            (nil, nil, nil, nil),
            ([1, 3], nil, nil, nil),
            (nil, base.addingTimeInterval(20 * 86_400), base.addingTimeInterval(70 * 86_400), nil),
            (nil, nil, nil, allow),
            ([2], base.addingTimeInterval(10 * 86_400), nil, allow),
        ]
        let queries = [pool[0], pool[17], unitVector(dimension, &rng)]
        var compared = 0
        for query in queries {
            for shape in filters {
                for limit in [1, 7, 200] {
                    for perThread in [1, 3, 100] {
                        for threshold: Float in [-1, 0, 0.3] {
                            let filter = SemanticIndex.Filter(accounts: shape.accounts, after: shape.after, before: shape.before,
                                                              allowList: shape.allow, limit: limit, perThread: perThread,
                                                              threshold: threshold)
                            let hits = await index.search(query, filter: filter)
                            let expected = referenceSearch(slots, query: query, dimension: dimension, filter: filter)
                            #expect(hits == expected, "limit \(limit), perThread \(perThread), threshold \(threshold)")
                            compared += 1
                        }
                    }
                }
            }
        }
        #expect(compared == 405)
        #expect(await index.search(queries[0], filter: .init(perThread: 0)).isEmpty)
    }

    @Test func streamedLoadEqualsPreviousLoad() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let dimension = 32
        var rng = Generator(state: 77)
        var written: [Int64: SemanticIndex.Entry] = [:]
        var vectors: [Int64: [Float]] = [:]
        let queries = (0..<4).map { _ in unitVector(dimension, &rng) }
        let filter = SemanticIndex.Filter(limit: 50, perThread: 2, threshold: -1)
        var before: [[SemanticIndex.Hit]] = []
        do {
            let index = try SemanticIndex(location: .directory(folder))
            try await index.activate(embeddingSpace("load", dimension: dimension), probes: [])
            var items: [(entry: SemanticIndex.Entry, vector: [Float])] = []
            for mid in Int64(1)...2_000 {
                let gmailID = mid % 3 == 0 ? "g\(mid)" : String(format: "%016llx", 0x18C0_0000_0000_0000 + UInt64(mid))
                let entry = makeEntry(mid, account: 1 + mid % 4, thread: 1 + mid / 3, seconds: baseSeconds + mid * 61,
                                      gmailID: gmailID, source: 1 + Int(mid % 2))
                written[mid] = entry
                vectors[mid] = unitVector(dimension, &rng)
                items.append((entry, vectors[mid]!))
                if items.count == 100 {
                    try await index.upsert(items)
                    items = []
                }
            }
            try await index.remove(mids: [10, 500, 1_999])
            for mid: Int64 in [10, 500, 1_999] { written[mid] = nil }
            for mid in written.keys { #expect(await index.entry(mid: mid) == written[mid]) }
            for query in queries { before.append(await index.search(query, filter: filter)) }
            await index.close()
        }
        let reopened = try SemanticIndex(location: .directory(folder))
        #expect(reopened.openedAfterCleanShutdown)
        #expect(await reopened.count == written.count)
        for (mid, entry) in written {
            let loaded = await reopened.entry(mid: mid)
            #expect(loaded == entry)
            #expect(loaded?.digest == digest(mid))
            #expect(loaded?.digest.count == 16)
        }
        #expect(await reopened.entry(mid: 500) == nil)
        for (offset, query) in queries.enumerated() { #expect(await reopened.search(query, filter: filter) == before[offset]) }
        let decoded = await reopened.vector(mid: 1)
        #expect(decoded.map { EmbeddingMath.dot(EmbeddingMath.normalized($0), vectors[1]!) > 0.99 } == true)
    }

    @Test func aStoredDigestThatIsNot16BytesLeavesItsSlotFree() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        var rng = Generator(state: 5)
        do {
            let index = try SemanticIndex(location: .directory(folder))
            try await index.activate(embeddingSpace("digest", dimension: 16), probes: [])
            try await index.upsert((Int64(1)...20).map { (entry: makeEntry($0), vector: unitVector(16, &rng)) })
            await index.close()
        }
        do {
            let db = try SidecarDatabase(path: folder.appendingPathComponent(SemanticIndex.databaseName).path)
            try db.run("UPDATE slots SET text_digest = x'01' WHERE mid = 5")
            db.close()
        }
        let reopened = try SemanticIndex(location: .directory(folder))
        #expect(await reopened.count == 19)
        #expect(await reopened.entry(mid: 5) == nil)
        #expect(await reopened.entry(mid: 6) == makeEntry(6))
        try await reopened.upsert([(makeEntry(5), unitVector(16, &rng))])
        #expect(await reopened.entry(mid: 5) == makeEntry(5))
        #expect(await reopened.count == 20)
    }

    @Test func upsertRefusesDigestsThatAreNot16Bytes() async throws {
        var rng = Generator(state: 9)
        let index = try SemanticIndex(location: .inMemory)
        try await index.activate(embeddingSpace("refuse", dimension: 16), probes: [])
        try await index.upsert([(makeEntry(1), unitVector(16, &rng))])
        var short = makeEntry(2)
        short.digest = Data([1, 2, 3])
        let batch = [(entry: makeEntry(3), vector: unitVector(16, &rng)), (entry: short, vector: unitVector(16, &rng))]
        await #expect(throws: SidecarError.format("digest")) { try await index.upsert(batch) }
        #expect(await index.mids() == [1])
        try await index.upsert([(makeEntry(3), unitVector(16, &rng))])
        #expect(await index.mids() == [1, 3])
    }

    @Test func entriesMatchSingleLookups() async throws {
        var rng = Generator(state: 21)
        let index = try SemanticIndex(location: .inMemory)
        try await index.activate(embeddingSpace("batch", dimension: 16), probes: [])
        try await index.upsert((Int64(1)...40).map { (entry: makeEntry($0, thread: $0 / 4), vector: unitVector(16, &rng)) })
        try await index.remove(mids: [7, 8])
        let asked: [Int64] = Array(1...45)
        let batch = await index.entries(mids: asked)
        #expect(batch.count == 38)
        for mid in asked { #expect(batch[mid] == (await index.entry(mid: mid))) }
        #expect(await index.entries(mids: []).isEmpty)
    }

    @Test func cleanReopenSkipsQuickCheckDirtyReopenRunsIt() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        var rng = Generator(state: 13)
        let start = Date(timeIntervalSince1970: TimeInterval(baseSeconds))
        let hour: TimeInterval = 3_600
        do {
            let index = try SemanticIndex(location: .directory(folder), now: start)
            #expect(index.ranQuickCheckOnOpen)
            try await index.activate(embeddingSpace("check", dimension: 16), probes: [])
            try await index.upsert((Int64(1)...10).map { (entry: makeEntry($0), vector: unitVector(16, &rng)) })
            await index.close()
        }
        do {
            let index = try SemanticIndex(location: .directory(folder), now: start.addingTimeInterval(hour))
            #expect(!index.ranQuickCheckOnOpen)
            #expect(await index.count == 10)
        }
        do {
            let index = try SemanticIndex(location: .directory(folder), now: start.addingTimeInterval(2 * hour))
            #expect(!index.openedAfterCleanShutdown)
            #expect(index.ranQuickCheckOnOpen)
            #expect(await index.count == 10)
            await index.close()
        }
        do {
            let index = try SemanticIndex(location: .directory(folder), now: start.addingTimeInterval(3 * hour))
            #expect(!index.ranQuickCheckOnOpen)
            await index.close()
        }
        do {
            let index = try SemanticIndex(location: .directory(folder), now: start.addingTimeInterval(2 * hour + 7 * 86_400))
            #expect(index.ranQuickCheckOnOpen)
            #expect(await index.count == 10)
            await index.close()
        }
        do {
            let index = try SemanticIndex(location: .directory(folder), now: start.addingTimeInterval(-86_400))
            #expect(index.ranQuickCheckOnOpen)
            await index.close()
        }
        let memory = try SemanticIndex(location: .inMemory)
        #expect(!memory.ranQuickCheckOnOpen)
    }

    @Test func adoptFailureKeepsOldSpaceUsable() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        var rng = Generator(state: 31)
        let old = embeddingSpace("adopt-a", dimension: 16)
        let new = embeddingSpace("adopt-b", dimension: 16)
        let query = unitVector(16, &rng)
        let filter = SemanticIndex.Filter(limit: 20, perThread: 2, threshold: -1)
        let blocker = SemanticIndex.spaceFolder(folder, new.id)
        var hits: [SemanticIndex.Hit] = []
        do {
            let index = try SemanticIndex(location: .directory(folder))
            try await index.activate(old, probes: [])
            try await index.upsert((Int64(1)...50).map { (entry: makeEntry($0, thread: $0 / 3), vector: unitVector(16, &rng)) })
            hits = await index.search(query, filter: filter)
            let vector = await index.vector(mid: 1)
            #expect(hits.count == 20)
            try Data("not a folder".utf8).write(to: blocker)
            await #expect(throws: (any Error).self) { try await index.adopt(new) }
            #expect(await index.activeSpace?.id == old.id)
            #expect(await index.search(query, filter: filter) == hits)
            #expect(await index.vector(mid: 1) == vector)
            #expect(try await index.verifyRecentSlots(since: .distantPast).isEmpty)
            try await index.upsert([(makeEntry(51, thread: 99), unitVector(16, &rng))])
            #expect(await index.count == 51)
            try await index.remove(mids: [51])
            await index.close()
        }
        do {
            let index = try SemanticIndex(location: .directory(folder))
            #expect(await index.activeSpace?.id == old.id)
            #expect(await index.count == 50)
            #expect(await index.search(query, filter: filter) == hits)
            try FileManager.default.removeItem(at: blocker)
            try await index.adopt(new)
            #expect(await index.activeSpace?.id == new.id)
            #expect(await index.search(query, filter: filter) == hits)
            await index.close()
        }
        let reopened = try SemanticIndex(location: .directory(folder))
        #expect(await reopened.activeSpace?.id == new.id)
        #expect(await reopened.count == 50)
        #expect(await reopened.search(query, filter: filter) == hits)
        #expect(!FileManager.default.fileExists(atPath: SemanticIndex.spaceFolder(folder, old.id).path))
    }

    @Test func adoptReplacesAStaleDestinationFolder() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        var rng = Generator(state: 41)
        let old = embeddingSpace("stale-a", dimension: 16)
        let new = embeddingSpace("stale-b", dimension: 16)
        let query = unitVector(16, &rng)
        let filter = SemanticIndex.Filter(limit: 10, threshold: -1)
        var hits: [SemanticIndex.Hit] = []
        do {
            let index = try SemanticIndex(location: .directory(folder))
            try await index.activate(old, probes: [])
            try await index.upsert((Int64(1)...12).map { (entry: makeEntry($0), vector: unitVector(16, &rng)) })
            hits = await index.search(query, filter: filter)
            let stale = SemanticIndex.spaceFolder(folder, new.id)
            try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
            try Data("left over".utf8).write(to: stale.appendingPathComponent("vectors.i8"))
            try await index.adopt(new)
            #expect(await index.activeSpace?.id == new.id)
            #expect(await index.search(query, filter: filter) == hits)
            await index.close()
        }
        let reopened = try SemanticIndex(location: .directory(folder))
        #expect(await reopened.activeSpace?.id == new.id)
        #expect(await reopened.count == 12)
        #expect(await reopened.search(query, filter: filter) == hits)
    }

    @Test func adoptInMemoryKeepsVectors() async throws {
        var rng = Generator(state: 43)
        let index = try SemanticIndex(location: .inMemory)
        try await index.activate(embeddingSpace("mem-a", dimension: 16), probes: [])
        try await index.upsert((Int64(1)...8).map { (entry: makeEntry($0), vector: unitVector(16, &rng)) })
        let query = unitVector(16, &rng)
        let hits = await index.search(query, filter: .init(threshold: -1))
        try await index.adopt(embeddingSpace("mem-b", dimension: 16))
        #expect(await index.activeSpace?.modelVersion == "mem-b")
        #expect(await index.search(query, filter: .init(threshold: -1)) == hits)
    }

    @Test func remapFailureKeepsMapping() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ohsemantic-map-\(UUID().uuidString)", // temp-ok: removed by the defer below
                                                                                      isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dimension = 16
        let stride = Int8Quantizer.stride(dimension: dimension)
        var rng = Generator(state: 51)
        let file = try MappedSlotFile(url: directory.appendingPathComponent("vectors.i8"), dimension: dimension, stride: stride,
                                      spaceID: "remap")
        let first = Int8Quantizer.encode(unitVector(dimension, &rng), dimension: dimension)
        try file.write(first, slot: 0)
        let capacity = file.capacity
        #expect(capacity > 0)
        #expect(file.isUsable)

        file.mapFile = { _, _ in nil }
        #expect(throws: SidecarError.self) { try file.ensureCapacity(capacity + 1) }
        #expect(file.capacity == capacity)
        #expect(file.isUsable)
        #expect(Array(UnsafeRawBufferPointer(start: file.pointer(slot: 0), count: stride)) == first)
        let second = Int8Quantizer.encode(unitVector(dimension, &rng), dimension: dimension)
        try file.write(second, slot: capacity - 1)
        #expect(Array(UnsafeRawBufferPointer(start: file.pointer(slot: capacity - 1), count: stride)) == second)
        #expect(throws: SidecarError.self) { try file.write(second, slot: capacity) }
        #expect(file.capacity == capacity)

        file.mapFile = MappedSlotFile.systemMap
        try file.write(second, slot: capacity)
        #expect(file.capacity > capacity)
        #expect(Array(UnsafeRawBufferPointer(start: file.pointer(slot: 0), count: stride)) == first)
        #expect(Array(UnsafeRawBufferPointer(start: file.pointer(slot: capacity), count: stride)) == second)

        file.close()
        #expect(!file.isUsable)
        #expect(throws: SidecarError.self) { try file.write(first, slot: 0) }
        #expect(throws: SidecarError.self) { try file.sync() }
    }

    @Test func cachedStatementsKeepWritesCorrectAcrossReopen() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        var rng = Generator(state: 61)
        var expected = Set<Int64>()
        do {
            let index = try SemanticIndex(location: .directory(folder))
            try await index.activate(embeddingSpace("cache", dimension: 16), probes: [])
            for round in Int64(0)..<20 {
                let mids = (round * 10 + 1)...(round * 10 + 10)
                try await index.upsert(mids.map { (entry: makeEntry($0, account: 1 + $0 % 2), vector: unitVector(16, &rng)) })
                expected.formUnion(mids)
                let dropped = [round * 10 + 2, round * 10 + 5]
                try await index.remove(mids: dropped)
                expected.subtract(dropped)
                try await index.upsert([(makeEntry(round * 10 + 5), unitVector(16, &rng))])
                expected.insert(round * 10 + 5)
                try await index.addPending(mids.map { (mid: $0 + 1_000, account: 1 + $0 % 2) })
                try await index.removePending(mids.filter { $0 % 3 == 0 }.map { $0 + 1_000 })
            }
            #expect(await Set(index.mids()) == expected)
            await index.close()
        }
        let reopened = try SemanticIndex(location: .directory(folder))
        #expect(await Set(reopened.mids()) == expected)
        let pending = try await reopened.pendingByAccount()
        let expectedPending = (Int64(1)...200).filter { $0 % 3 != 0 }.map { $0 + 1_000 }
        #expect(Set(pending.values.flatMap { $0 }) == Set(expectedPending))
        #expect(pending[1]?.allSatisfy { ($0 - 1_000) % 2 == 0 } == true)
    }
}
