import Darwin
import Foundation
import OpenHumanAI
import OpenHumanSemanticIndex
import Testing
@testable import OpenHumanSemanticIndex

/// Gated benchmark for the semantic index: `OPENHUMAN_PERF=1`. It uses only APIs that predate the load and search
/// changes, so the same file can measure the code before and after them. `OPENHUMAN_PERF_SLOTS` overrides the slot
/// count and `OPENHUMAN_PERF_REPORT` names a file for the report.
private enum SemanticPerfEnvironment {
    static var enabled: Bool { ProcessInfo.processInfo.environment["OPENHUMAN_PERF"] == "1" }
    static var slots: Int { ProcessInfo.processInfo.environment["OPENHUMAN_PERF_SLOTS"].flatMap(Int.init) ?? 300_000 }
    static var reportPath: String? { ProcessInfo.processInfo.environment["OPENHUMAN_PERF_REPORT"] }
    #if DEBUG
    static let buildKind = "debug"
    #else
    static let buildKind = "release"
    #endif
}

private struct PerfGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}

private struct PerfSample {
    var name: String
    var millis: [Double]

    var p50: Double { percentile(0.5) }
    var p95: Double { percentile(0.95) }
    var max: Double { millis.max() ?? 0 }

    func percentile(_ p: Double) -> Double {
        let sorted = millis.sorted()
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((Double(sorted.count) * p).rounded(.up))
        return sorted[Swift.min(sorted.count - 1, Swift.max(0, rank - 1))]
    }
}

private func millis(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

private func memory() -> (resident: UInt64, peak: UInt64) {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    guard status == KERN_SUCCESS else { return (0, 0) }
    return (info.resident_size, info.resident_size_max)
}

private func megabytes(_ bytes: Int64) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }

@Suite(.serialized) struct SemanticIndexPerfTests {
    @Test(.enabled(if: SemanticPerfEnvironment.enabled)) func semanticPerf() async throws {
        let slots = SemanticPerfEnvironment.slots
        let dimension = 384
        let space = EmbeddingSpace(providerID: "fake.embedding", modelVersion: "perf", dimension: dimension, maxInputTokens: nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ohsemantic-perf-\(UUID().uuidString)", // temp-ok: removed by the defer below
                                                                                 isDirectory: true)
        let folder = root.appendingPathComponent(SemanticIndex.folderName, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var rng = PerfGenerator(state: 384)

        do {
            let index = try SemanticIndex(location: .directory(folder))
            try await index.activate(space, probes: [])
            await index.close()
        }
        let clock = ContinuousClock()
        let fillStart = clock.now
        do {
            let db = try SidecarDatabase(path: folder.appendingPathComponent(SemanticIndex.databaseName).path)
            try db.execute("""
                WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < \(slots - 1))
                INSERT INTO slots (space_id, slot, mid, chunk, gmail_message_id, account_id, tid, internal_date, source,
                                   text_digest, crc32, embedded_at)
                SELECT '\(space.id)', i, i + 1, 0, printf('%016x', 1783000000000000000 + i), 1 + i % 3, 1 + i / 4,
                       1790000000000 - i * 60000, 2, zeroblob(16), 0, 1790000000000 FROM n;
                """)
            db.close()
        }
        do {
            let stride = Int8Quantizer.stride(dimension: dimension)
            let file = try MappedSlotFile(url: SemanticIndex.spaceFolder(folder, space.id).appendingPathComponent("vectors.i8"),
                                          dimension: dimension, stride: stride, spaceID: space.id)
            try file.ensureCapacity(slots)
            var bytes = [UInt8](repeating: 0, count: stride)
            let scale = Float(1) / (127 * (Float(dimension) / 3).squareRoot())
            withUnsafeBytes(of: scale.bitPattern.littleEndian) { bytes.replaceSubrange(dimension..<dimension + 4, with: $0) }
            for slot in 0..<slots {
                for word in 0..<(dimension / 8) {
                    var value = rng.next()
                    for offset in 0..<8 {
                        bytes[word * 8 + offset] = UInt8(bitPattern: Int8(Int(value & 0xFF) % 255 - 127))
                        value >>= 8
                    }
                }
                try file.write(bytes, slot: slot)
            }
            try file.sync()
            file.close()
        }
        let fillMs = millis(clock.now - fillStart)

        let before = memory()
        let openStart = clock.now
        let index = try SemanticIndex(location: .directory(folder))
        let openMs = millis(clock.now - openStart)
        let after = memory()
        #expect(await index.count == slots)

        let filter = SemanticIndex.Filter(limit: 200, perThread: 3)
        let queries = (0..<53).map { _ in
            EmbeddingMath.normalized((0..<dimension).map { _ in Float.random(in: -1...1, using: &rng) })
        }
        var searchMs: [Double] = []
        for (offset, query) in queries.enumerated() {
            let started = clock.now
            let hits = await index.search(query, filter: filter)
            let elapsed = millis(clock.now - started)
            if offset >= 3 { searchMs.append(elapsed) }
            #expect(hits.count == 200)
        }

        var upsertMs: [Double] = []
        for batch in 0..<30 {
            let items = (0..<32).map { offset -> (entry: SemanticIndex.Entry, vector: [Float]) in
                let mid = Int64(slots + 1 + batch * 32 + offset)
                let digest = withUnsafeBytes(of: mid.littleEndian) { Data($0) } + Data(repeating: 0x5A, count: 8)
                let entry = SemanticIndex.Entry(mid: mid, account: 1, thread: mid, gmailID: String(format: "%016llx", UInt64(mid)),
                                                internalDate: Date(timeIntervalSince1970: 1_790_000_000), source: 2, digest: digest)
                return (entry, EmbeddingMath.normalized((0..<dimension).map { _ in Float.random(in: -1...1, using: &rng) }))
            }
            let started = clock.now
            try await index.upsert(items)
            upsertMs.append(millis(clock.now - started))
        }
        let resident = memory()
        await index.close()

        let samples = [
            PerfSample(name: "semantic open (\(slots) slots)", millis: [openMs]),
            PerfSample(name: "semantic search limit 200 perThread 3", millis: searchMs),
            PerfSample(name: "semantic upsert 32", millis: upsertMs),
        ]
        var lines = ["", "=== OpenHumanSemanticIndex performance report ===",
                     "build: \(SemanticPerfEnvironment.buildKind)",
                     "corpus: \(slots) slots, dimension \(dimension), 3 accounts, 4 slots per thread", ""]
        let width = (samples.map(\.name.count).max() ?? 10) + 2
        func pad(_ s: String) -> String { s + String(repeating: " ", count: Swift.max(0, width - s.count)) }
        lines.append(pad("operation") + "n      p50 ms    p95 ms    max ms  budget ms  result")
        for sample in samples {
            lines.append(pad(sample.name) + String(format: "%-5d %9.3f %9.3f %9.3f", sample.millis.count, sample.p50, sample.p95,
                                                   sample.max) + "         -  info")
        }
        lines.append("")
        lines.append("note: fill (not measured code) \(String(format: "%.0f", fillMs)) ms")
        lines.append("note: open resident delta \(megabytes(Int64(after.resident) - Int64(before.resident)))")
        lines.append("note: open peak resident delta \(megabytes(Int64(after.peak) - Int64(before.peak))) "
                     + "(process high-water mark; run this test alone)")
        lines.append("note: resident after searches and upserts \(megabytes(Int64(resident.resident) - Int64(before.resident))) above pre-open")
        lines.append("")
        let text = lines.joined(separator: "\n")
        print(text)
        if let path = SemanticPerfEnvironment.reportPath { try? text.write(toFile: path, atomically: true, encoding: .utf8) }
    }
}
