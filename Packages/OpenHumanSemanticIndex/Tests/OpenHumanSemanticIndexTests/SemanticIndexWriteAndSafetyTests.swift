import Foundation
import OpenHumanAI
import Testing
@testable import OpenHumanSemanticIndex

private struct TestRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}

private func makeUnit(_ dimension: Int, _ rng: inout TestRNG) -> [Float] {
    EmbeddingMath.normalized((0..<dimension).map { _ in Float.random(in: -1...1, using: &rng) })
}

private func makeSpace(_ version: String, dimension: Int) -> EmbeddingSpace {
    EmbeddingSpace(providerID: "fake.embedding", modelVersion: version, dimension: dimension, maxInputTokens: nil)
}

private func makeDigest(_ mid: Int64, salt: Int64 = 0) -> Data {
    withUnsafeBytes(of: mid.littleEndian) { Data($0) }
        + withUnsafeBytes(of: (mid &+ salt &* 31).bigEndian) { Data($0) }
}

private func makeEntry(_ mid: Int64, account: Int64 = 1, thread: Int64? = nil, seconds: Int64 = 1_790_000_000,
                       gmailID: String? = nil, salt: Int64 = 0) -> SemanticIndex.Entry {
    SemanticIndex.Entry(mid: mid, account: account, thread: thread ?? mid, gmailID: gmailID ?? "g\(mid)",
                        internalDate: Date(timeIntervalSince1970: TimeInterval(seconds)), source: 2,
                        digest: makeDigest(mid, salt: salt))
}

private func makeScratchFolder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("ohsemantic-writes-\(UUID().uuidString)", isDirectory: true) // temp-ok: callers remove the parent folder in a defer
        .appendingPathComponent(SemanticIndex.folderName, isDirectory: true)
}

private func scalarScore(query: [Int8], queryScale: Float, slot: [UInt8], dimension: Int) -> Float {
    var sum: Int32 = 0
    for i in 0..<dimension { sum &+= Int32(query[i]) &* Int32(Int8(bitPattern: slot[i])) }
    let scale = slot.withUnsafeBytes {
        Float(bitPattern: UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: dimension, as: UInt32.self)))
    }
    return Float(sum) * queryScale * scale
}

@Suite("Semantic index writes and safety")
struct SemanticIndexWriteAndSafetyTests {
    @Test func scoreAndDirectEncodeMatchScalarReferenceAcrossAlignments() {
        var rng = TestRNG(state: 99)
        for dimension in [1, 7, 8, 15, 16, 17, 31, 32, 64, 384] {
            let v = makeUnit(dimension, &rng)
            let q = makeUnit(dimension, &rng)
            let (qInt8, qScale) = Int8Quantizer.quantize(q, dimension: dimension)
            let (vInt8, vScale) = Int8Quantizer.quantize(v, dimension: dimension)

            var reference = [UInt8](repeating: 0, count: Int8Quantizer.stride(dimension: dimension))
            for i in 0..<dimension { reference[i] = UInt8(bitPattern: vInt8[i]) }
            withUnsafeBytes(of: vScale.bitPattern.littleEndian) { reference.replaceSubrange(dimension..<dimension + 4, with: $0) }

            let encoded = Int8Quantizer.encode(v, dimension: dimension)
            #expect(encoded == reference, "dimension \(dimension)")

            let scoreResult = qInt8.withUnsafeBufferPointer { qBuf in
                encoded.withUnsafeBytes { slotBuf in
                    Int8Quantizer.score(query: qBuf, queryScale: qScale, slot: slotBuf.baseAddress!, dimension: dimension)
                }
            }
            let scalarResult = scalarScore(query: qInt8, queryScale: qScale, slot: encoded, dimension: dimension)
            #expect(scoreResult == scalarResult, "dimension \(dimension)")
        }

        // Saturated values exercise the largest possible sums at the production dimension.
        let dimension = 384
        let extremeQuery = (0..<dimension).map { Int8($0 % 2 == 0 ? 127 : -127) }
        var extremeSlot = [UInt8](repeating: 0, count: Int8Quantizer.stride(dimension: dimension))
        for i in 0..<dimension { extremeSlot[i] = UInt8(bitPattern: Int8(i % 2 == 0 ? 127 : -127)) }
        withUnsafeBytes(of: Float(0.5).bitPattern.littleEndian) { extremeSlot.replaceSubrange(dimension..<dimension + 4, with: $0) }
        let extremeScore = extremeQuery.withUnsafeBufferPointer { qBuf in
            extremeSlot.withUnsafeBytes { Int8Quantizer.score(query: qBuf, queryScale: 0.25, slot: $0.baseAddress!, dimension: dimension) }
        }
        #expect(extremeScore == scalarScore(query: extremeQuery, queryScale: 0.25, slot: extremeSlot, dimension: dimension))
        #expect(extremeScore == Float(127 * 127 * dimension) * 0.25 * 0.5)

        // Non-finite, zero, and short vectors produce valid zero-padded slots.
        let special = Int8Quantizer.encode([.nan, .infinity, -0.5, 0.25], dimension: 8)
        #expect(special.count == Int8Quantizer.stride(dimension: 8))
        #expect(special[0] == 0 && special[1] == 0 && special[4] == 0 && special[7] == 0)
        let zeroed = Int8Quantizer.encode([Float](repeating: 0, count: 16), dimension: 16)
        #expect(zeroed.allSatisfy { $0 == 0 })
    }

    @Test func duplicateMidsInUpsertAndRemovePreserveSlotAndProgressInvariants() async throws {
        let folder = makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        var rng = TestRNG(state: 123)
        let dim = 16
        let v1 = makeUnit(dim, &rng)
        let v2 = makeUnit(dim, &rng)

        do {
            let index = try SemanticIndex(location: .directory(folder))
            try await index.activate(makeSpace("dup", dimension: dim), probes: [])

            // Duplicate mid in a single upsert keeps the last occurrence and allocates only one slot.
            try await index.upsert([
                (makeEntry(1, gmailID: "g1-old", salt: 1), v1),
                (makeEntry(2, gmailID: "g2"), makeUnit(dim, &rng)),
                (makeEntry(1, gmailID: "g1-new", salt: 2), v2),
                (makeEntry(3, gmailID: "g3"), makeUnit(dim, &rng)),
            ])
            #expect(await index.count == 3)
            #expect(await index.mids() == [1, 2, 3])
            #expect(await index.entry(mid: 1)?.gmailID == "g1-new")
            let hits = await index.search(v2, filter: .init(limit: 10, perThread: 10, threshold: -1))
            #expect(hits.map(\.mid).filter { $0 == 1 }.count == 1)

            // Duplicate mids in a single remove decrement once and never push the same slot twice into freeSlots.
            try await index.remove(mids: [2, 2, 2, 999])
            #expect(await index.count == 2)
            #expect(await index.mids() == [1, 3])

            // Inserting two new messages after removing one must keep both distinct without slot collision.
            try await index.upsert([
                (makeEntry(4, gmailID: "g4"), v1),
                (makeEntry(5, gmailID: "g5"), v2),
            ])
            #expect(await index.count == 4)
            #expect(await index.mids() == [1, 3, 4, 5])
            try await index.addFailed(3)
            #expect(try await index.failedCount() == 3)
            await index.close()
        }

        let reopened = try SemanticIndex(location: .directory(folder))
        #expect(await reopened.count == 4)
        #expect(await reopened.mids() == [1, 3, 4, 5])
        #expect(await reopened.entry(mid: 1)?.gmailID == "g1-new")
        #expect(try await reopened.failedCount() == 3)
        #expect(try await reopened.verifyRecentSlots(since: .distantPast).isEmpty)
        await reopened.close()
    }

    @Test func allowListFastPathMatchesFullScanAcrossThresholds() async throws {
        let dim = 24
        var rng = TestRNG(state: 456)
        let index = try SemanticIndex(location: .inMemory)
        try await index.activate(makeSpace("allow", dimension: dim), probes: [])
        let base: Int64 = 1_790_000_000
        let items = (Int64(1)...200).map { mid in
            (entry: makeEntry(mid, account: 1 + mid % 3, thread: 1 + mid / 5, seconds: base + mid * 3_600),
             vector: makeUnit(dim, &rng))
        }
        try await index.upsert(items)

        let query = makeUnit(dim, &rng)
        let allHits = await index.search(query, filter: .init(limit: 500, perThread: 100, threshold: -2))
        let allByMid = Dictionary(uniqueKeysWithValues: allHits.map { ($0.mid, $0) })

        for size in [0, 1, 5, 25, 49, 50, 75, 200] {
            let allow = Set((1...200).shuffled(using: &rng).prefix(size).map(Int64.init))
            let filter = SemanticIndex.Filter(accounts: [1, 2],
                                              after: Date(timeIntervalSince1970: TimeInterval(base + 20 * 3_600)),
                                              before: Date(timeIntervalSince1970: TimeInterval(base + 180 * 3_600)),
                                              allowList: allow, limit: 15, perThread: 2, threshold: -1)
            let actual = await index.search(query, filter: filter)

            var expected: [SemanticIndex.Hit] = []
            var perThread: [Int64: Int] = [:]
            for hit in allHits {
                guard allow.contains(hit.mid), filter.accounts?.contains(hit.account) == true else { continue }
                let dateSec = base + hit.mid * 3_600
                guard dateSec >= base + 20 * 3_600, dateSec < base + 180 * 3_600 else { continue }
                let count = perThread[hit.thread, default: 0]
                guard count < filter.perThread else { continue }
                perThread[hit.thread] = count + 1
                expected.append(hit)
                if expected.count >= filter.limit { break }
            }
            #expect(actual == expected, "allowList size \(size)")
            for hit in actual { #expect(allByMid[hit.mid] == hit) }
        }
    }

    @Test func contiguousRunsAndStaleFreeSlotsRecoverCleanlyOnReopen() async throws {
        let folder = makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        var rng = TestRNG(state: 789)
        let dim = 32
        let space = makeSpace("runs", dimension: dim)

        do {
            let index = try SemanticIndex(location: .directory(folder))
            try await index.activate(space, probes: [])
            let batch = (Int64(1)...64).map { (entry: makeEntry($0, thread: $0), vector: makeUnit(dim, &rng)) }
            try await index.upsert(batch)
            // Remove a contiguous middle run and a contiguous tail run.
            try await index.remove(mids: Array(Int64(10)...29) + Array(Int64(60)...64))
            #expect(await index.count == 39)
            await index.close()
        }

        // Inject a stale occupied slot into free_slots to verify load() heals it.
        do {
            let db = try SidecarDatabase(path: folder.appendingPathComponent(SemanticIndex.databaseName).path)
            try db.run("INSERT OR IGNORE INTO free_slots (space_id, slot) VALUES (?, 0)", [.text(space.id)])
            db.close()
        }

        let reopened = try SemanticIndex(location: .directory(folder))
        #expect(await reopened.count == 39)
        #expect(try await reopened.verifyRecentSlots(since: .distantPast).isEmpty)

        // Writing 30 new messages reuses freed slots and appends cleanly without touching live slot 0 (mid 1).
        let beforeFirst = await reopened.entry(mid: 1)
        try await reopened.upsert((Int64(100)...129).map { (entry: makeEntry($0), vector: makeUnit(dim, &rng)) })
        #expect(await reopened.count == 69)
        #expect(await reopened.entry(mid: 1) == beforeFirst)
        #expect(try await reopened.verifyRecentSlots(since: .distantPast).isEmpty)
        await reopened.close()
    }
}
