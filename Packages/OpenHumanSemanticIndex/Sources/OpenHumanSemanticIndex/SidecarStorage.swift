import Darwin
import Foundation
import SQLite3

enum SidecarError: Error, Equatable {
    case open(Int32), statement(Int32), damaged(String), io(Int32), format(String)
}

enum SQLValue: Sendable, Hashable {
    case int(Int64), real(Double), text(String), blob(Data), null

    var int: Int64 { if case .int(let v) = self { return v }; if case .real(let v) = self { return Int64(v) }; return 0 }
    var text: String { if case .text(let v) = self { return v }; return "" }
    var blob: Data { if case .blob(let v) = self { return v }; return Data() }
    var isNull: Bool { self == .null }
}

final class SidecarDatabase {
    private var handle: OpaquePointer?
    private var cache: [String: OpaquePointer] = [:]

    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        guard status == SQLITE_OK, handle != nil else {
            sqlite3_close_v2(handle)
            handle = nil
            throw SidecarError.open(status)
        }
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit {
        finalizeCache()
        sqlite3_close_v2(handle)
    }

    func close() {
        finalizeCache()
        sqlite3_close_v2(handle)
        handle = nil
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw SidecarError.statement(sqlite3_errcode(handle)) }
    }

    func run(_ sql: String, _ arguments: [SQLValue] = []) throws {
        let statement = try prepare(sql, arguments)
        defer { sqlite3_finalize(statement) }
        let status = sqlite3_step(statement)
        guard status == SQLITE_DONE || status == SQLITE_ROW else { throw SidecarError.statement(status) }
    }

    /// Runs `sql` with a prepared statement kept for the life of the connection. Use it for statements that run
    /// once per row inside a loop.
    func runCached(_ sql: String, _ arguments: [SQLValue] = []) throws {
        let statement: OpaquePointer
        if let cached = cache[sql] {
            statement = cached
        } else {
            var fresh: OpaquePointer?
            let status = sqlite3_prepare_v2(handle, sql, -1, &fresh, nil)
            guard status == SQLITE_OK, let fresh else {
                sqlite3_finalize(fresh)
                throw SidecarError.statement(status)
            }
            cache[sql] = fresh
            statement = fresh
        }
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        defer { sqlite3_reset(statement) }
        Self.bind(statement, arguments)
        let status = sqlite3_step(statement)
        guard status == SQLITE_DONE || status == SQLITE_ROW else { throw SidecarError.statement(status) }
    }

    func rows(_ sql: String, _ arguments: [SQLValue] = []) throws -> [[SQLValue]] {
        let statement = try prepare(sql, arguments)
        defer { sqlite3_finalize(statement) }
        var result: [[SQLValue]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw SidecarError.statement(status) }
            let columns = sqlite3_column_count(statement)
            result.append((0..<columns).map { column in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: return .int(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
                case SQLITE_TEXT: return .text(sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "")
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return .blob(Data()) }
                    return .blob(Data(bytes: bytes, count: count))
                default: return .null
                }
            })
        }
        return result
    }

    /// Steps through the rows of `sql` without building per-row arrays. `body` reads the current row with the column
    /// helpers below; the statement must not escape `body`.
    func forEachRow(_ sql: String, _ arguments: [SQLValue] = [], _ body: (OpaquePointer) throws -> Void) throws {
        let statement = try prepare(sql, arguments)
        defer { sqlite3_finalize(statement) }
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW, let statement else { throw SidecarError.statement(status) }
            try body(statement)
        }
    }

    static func int(_ statement: OpaquePointer, _ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }

    static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, column) else { return "" }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    /// Reads a 16-byte blob as two words. Returns nil when the column is not exactly 16 bytes.
    static func blob16(_ statement: OpaquePointer, _ column: Int32) -> (UInt64, UInt64)? {
        let bytes = sqlite3_column_blob(statement, column)
        guard sqlite3_column_bytes(statement, column) == 16, let bytes else { return nil }
        return words16(UnsafeRawBufferPointer(start: bytes, count: 16))
    }

    static func words16(_ bytes: UnsafeRawBufferPointer) -> (UInt64, UInt64)? {
        guard bytes.count == 16 else { return nil }
        return (bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self), bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
    }

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String, _ arguments: [SQLValue]) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard status == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw SidecarError.statement(status)
        }
        Self.bind(statement, arguments)
        return statement
    }

    private static func bind(_ statement: OpaquePointer?, _ arguments: [SQLValue]) {
        for (offset, value) in arguments.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .int(let v): sqlite3_bind_int64(statement, index, v)
            case .real(let v): sqlite3_bind_double(statement, index, v)
            case .text(let v): sqlite3_bind_text(statement, index, v, -1, sqliteTransient)
            case .blob(let v):
                _ = v.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), sqliteTransient) }
            case .null: sqlite3_bind_null(statement, index)
            }
        }
    }

    private func finalizeCache() {
        for statement in cache.values { sqlite3_finalize(statement) }
        cache = [:]
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

protocol SlotStorage: AnyObject {
    var stride: Int { get }
    var capacity: Int { get }
    var bytesOnDisk: Int64 { get }
    /// False once the storage is closed or lost its mapping. `pointer(slot:)` may only be called while this is true.
    var isUsable: Bool { get }
    func ensureCapacity(_ slots: Int) throws
    func write(_ bytes: [UInt8], slot: Int) throws
    func writeRun(_ pointer: UnsafeRawPointer, count: Int, startingAt slot: Int) throws
    func zero(slot: Int) throws
    func zeroRun(startingAt slot: Int, count: Int) throws
    func sync() throws
    func pointer(slot: Int) -> UnsafeRawPointer
    func relabel(dimension: Int, spaceID: String) throws
    func close()
}

final class MappedSlotFile: SlotStorage {
    static let headerSize = 64
    static let growth = 4 * 1024 * 1024
    private static let zeroChunk = [UInt8](repeating: 0, count: 64 * 1024)
    let stride: Int
    private(set) var capacity = 0
    private let fd: Int32
    private var isClosed = false
    private var map: UnsafeMutableRawPointer?
    private var mappedLength = 0
    /// Maps `length` bytes of `fd` read-only and returns nil on failure. Tests replace it to simulate a failed `mmap`.
    var mapFile: (_ fd: Int32, _ length: Int) -> UnsafeMutableRawPointer? = MappedSlotFile.systemMap

    init(url: URL, dimension: Int, stride: Int, spaceID: String) throws {
        self.stride = stride
        let existed = FileManager.default.fileExists(atPath: url.path)
        fd = Darwin.open(url.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else {
            isClosed = true
            throw SidecarError.io(errno)
        }
        var header = [UInt8](repeating: 0, count: Self.headerSize)
        if existed {
            let read = header.withUnsafeMutableBytes { Self.preadAll(fd: fd, buffer: $0.baseAddress!, count: Self.headerSize, offset: 0) }
            guard read == Self.headerSize, Self.header(dimension: dimension, stride: stride, spaceID: spaceID) == header else {
                throw SidecarError.format("vectors header")
            }
        } else {
            header = Self.header(dimension: dimension, stride: stride, spaceID: spaceID)
            try header.withUnsafeBytes { try Self.pwriteAll(fd: fd, buffer: $0.baseAddress!, count: Self.headerSize, offset: 0) }
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw SidecarError.io(errno) }
        capacity = max(0, (Int(info.st_size) - Self.headerSize) / stride)
        try remap()
    }

    deinit { close() }

    static func header(dimension: Int, stride: Int, spaceID: String) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: headerSize)
        bytes.replaceSubrange(0..<4, with: Array("OHSV".utf8))
        func put(_ value: UInt32, at offset: Int) { withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(offset..<offset + 4, with: $0) } }
        put(1, at: 4)
        put(UInt32(dimension), at: 8)
        put(UInt32(stride), at: 12)
        put(1, at: 16)
        let id = Array(spaceID.utf8.prefix(16))
        bytes.replaceSubrange(20..<20 + id.count, with: id)
        return bytes
    }

    var bytesOnDisk: Int64 { Int64(Self.headerSize + capacity * stride) }

    var isUsable: Bool { map != nil && !isClosed }

    func ensureCapacity(_ slots: Int) throws {
        guard slots > capacity else { return }
        guard !isClosed else { throw SidecarError.io(EBADF) }
        let needed = Self.headerSize + slots * stride
        let size = ((needed + Self.growth - 1) / Self.growth) * Self.growth
        guard ftruncate(fd, off_t(size)) == 0 else { throw SidecarError.io(errno) }
        let previous = capacity
        capacity = (size - Self.headerSize) / stride
        do {
            try remap()
        } catch {
            capacity = previous
            throw error
        }
    }

    func write(_ bytes: [UInt8], slot: Int) throws {
        guard !isClosed else { throw SidecarError.io(EBADF) }
        try ensureCapacity(slot + 1)
        let offset = off_t(Self.headerSize + slot * stride)
        let byteCount = min(bytes.count, stride)
        guard byteCount > 0 else { return }
        try bytes.withUnsafeBytes { try Self.pwriteAll(fd: fd, buffer: $0.baseAddress!, count: byteCount, offset: offset) }
    }

    func writeRun(_ pointer: UnsafeRawPointer, count: Int, startingAt slot: Int) throws {
        guard count > 0, slot >= 0 else { return }
        guard !isClosed else { throw SidecarError.io(EBADF) }
        try ensureCapacity(slot + count)
        let offset = off_t(Self.headerSize + slot * stride)
        try Self.pwriteAll(fd: fd, buffer: pointer, count: count * stride, offset: offset)
    }

    func zero(slot: Int) throws {
        try zeroRun(startingAt: slot, count: 1)
    }

    func zeroRun(startingAt slot: Int, count: Int) throws {
        guard count > 0, slot >= 0, slot < capacity else { return }
        guard !isClosed else { throw SidecarError.io(EBADF) }
        let clamped = min(count, capacity - slot)
        var remaining = clamped * stride
        var offset = off_t(Self.headerSize + slot * stride)
        try Self.zeroChunk.withUnsafeBytes { zeros in
            while remaining > 0 {
                let chunk = min(remaining, zeros.count)
                try Self.pwriteAll(fd: fd, buffer: zeros.baseAddress!, count: chunk, offset: offset)
                remaining -= chunk
                offset += off_t(chunk)
            }
        }
    }

    func sync() throws {
        guard !isClosed else { throw SidecarError.io(EBADF) }
        guard fsync(fd) == 0 else { throw SidecarError.io(errno) }
    }

    func relabel(dimension: Int, spaceID: String) throws {
        guard !isClosed else { throw SidecarError.io(EBADF) }
        let header = Self.header(dimension: dimension, stride: stride, spaceID: spaceID)
        try header.withUnsafeBytes { try Self.pwriteAll(fd: fd, buffer: $0.baseAddress!, count: Self.headerSize, offset: 0) }
        guard fsync(fd) == 0 else { throw SidecarError.io(errno) }
    }

    private static func pwriteAll(fd: Int32, buffer: UnsafeRawPointer, count: Int, offset: off_t) throws {
        var done = 0
        while done < count {
            let written = pwrite(fd, buffer.advanced(by: done), count - done, offset + off_t(done))
            if written > 0 {
                done += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                throw SidecarError.io(written == 0 ? EIO : errno)
            }
        }
    }

    private static func preadAll(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int, offset: off_t) -> Int {
        var done = 0
        while done < count {
            let got = pread(fd, buffer.advanced(by: done), count - done, offset + off_t(done))
            if got > 0 {
                done += got
            } else if got < 0 && errno == EINTR {
                continue
            } else {
                return got < 0 ? -1 : done
            }
        }
        return done
    }

    func pointer(slot: Int) -> UnsafeRawPointer {
        UnsafeRawPointer(map!).advanced(by: Self.headerSize + slot * stride)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        if let map { munmap(map, mappedLength) }
        map = nil
        if fd >= 0 { Darwin.close(fd) }
    }

    /// Maps the file at the current capacity. The new mapping is made before the old one is released, so a failed
    /// `mmap` leaves the previous mapping (and every pointer into it) valid.
    private func remap() throws {
        let length = Self.headerSize + capacity * stride
        guard let pointer = mapFile(fd, length) else { throw SidecarError.io(errno) }
        if let map { munmap(map, mappedLength) }
        map = pointer
        mappedLength = length
    }

    static func systemMap(_ fd: Int32, _ length: Int) -> UnsafeMutableRawPointer? {
        let pointer = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0)
        guard let pointer, pointer != UnsafeMutableRawPointer(bitPattern: -1) else { return nil }
        return pointer
    }
}

final class MemorySlots: SlotStorage {
    let stride: Int
    private var bytes: UnsafeMutableRawPointer
    private(set) var capacity: Int

    init(stride: Int) {
        self.stride = stride
        capacity = 64
        bytes = UnsafeMutableRawPointer.allocate(byteCount: capacity * stride, alignment: 16)
        bytes.initializeMemory(as: UInt8.self, repeating: 0, count: capacity * stride)
    }

    deinit { bytes.deallocate() }

    var bytesOnDisk: Int64 { 0 }

    var isUsable: Bool { true }

    func ensureCapacity(_ slots: Int) throws {
        guard slots > capacity else { return }
        let grown = max(slots, capacity * 2)
        let fresh = UnsafeMutableRawPointer.allocate(byteCount: grown * stride, alignment: 16)
        fresh.initializeMemory(as: UInt8.self, repeating: 0, count: grown * stride)
        fresh.copyMemory(from: bytes, byteCount: capacity * stride)
        bytes.deallocate()
        bytes = fresh
        capacity = grown
    }

    func write(_ data: [UInt8], slot: Int) throws {
        try ensureCapacity(slot + 1)
        let byteCount = min(data.count, stride)
        guard byteCount > 0 else { return }
        data.withUnsafeBytes { bytes.advanced(by: slot * stride).copyMemory(from: $0.baseAddress!, byteCount: byteCount) }
    }

    func writeRun(_ pointer: UnsafeRawPointer, count: Int, startingAt slot: Int) throws {
        guard count > 0, slot >= 0 else { return }
        try ensureCapacity(slot + count)
        bytes.advanced(by: slot * stride).copyMemory(from: pointer, byteCount: count * stride)
    }

    func zero(slot: Int) throws {
        try zeroRun(startingAt: slot, count: 1)
    }

    func zeroRun(startingAt slot: Int, count: Int) throws {
        guard count > 0, slot >= 0, slot < capacity else { return }
        let clamped = min(count, capacity - slot)
        bytes.advanced(by: slot * stride).initializeMemory(as: UInt8.self, repeating: 0, count: clamped * stride)
    }

    func sync() throws {}
    func relabel(dimension: Int, spaceID: String) throws {}
    func pointer(slot: Int) -> UnsafeRawPointer { UnsafeRawPointer(bytes.advanced(by: slot * stride)) }
    func close() {}
}

enum Int8Quantizer {
    static func stride(dimension: Int) -> Int { ((dimension + 4) + 15) / 16 * 16 }

    static func encode(_ vector: [Float], dimension: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: stride(dimension: dimension))
        bytes.withUnsafeMutableBytes { encode(vector, dimension: dimension, into: $0.baseAddress!) }
        return bytes
    }

    static func encode(_ vector: [Float], dimension: Int, into destination: UnsafeMutableRawPointer) {
        let totalBytes = stride(dimension: dimension)
        let count = min(dimension, vector.count)
        var largest: Float = 0
        vector.withUnsafeBufferPointer { source in
            for index in 0..<count {
                let value = source[index]
                if value.isFinite { largest = max(largest, abs(value)) }
            }
            let quantized = destination.assumingMemoryBound(to: Int8.self)
            if largest > 0 {
                let scale = largest / 127
                for index in 0..<count {
                    let value = source[index]
                    quantized[index] = value.isFinite ? Int8(max(-127, min(127, (value / scale).rounded()))) : 0
                }
                if count < dimension {
                    destination.advanced(by: count).initializeMemory(as: UInt8.self, repeating: 0, count: dimension - count)
                }
                var bits = scale.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { destination.advanced(by: dimension).copyMemory(from: $0.baseAddress!, byteCount: 4) }
                let tail = totalBytes - (dimension + 4)
                if tail > 0 {
                    destination.advanced(by: dimension + 4).initializeMemory(as: UInt8.self, repeating: 0, count: tail)
                }
            } else {
                destination.initializeMemory(as: UInt8.self, repeating: 0, count: totalBytes)
            }
        }
    }

    static func quantize(_ vector: [Float], dimension: Int) -> (values: [Int8], scale: Float) {
        let count = min(dimension, vector.count)
        var largest: Float = 0
        for index in 0..<count where vector[index].isFinite { largest = max(largest, abs(vector[index])) }
        guard largest > 0 else { return ([Int8](repeating: 0, count: dimension), 0) }
        let scale = largest / 127
        var values = [Int8](repeating: 0, count: dimension)
        for index in 0..<count where vector[index].isFinite {
            values[index] = Int8(max(-127, min(127, (vector[index] / scale).rounded())))
        }
        return (values, scale)
    }

    static func decode(_ pointer: UnsafeRawPointer, dimension: Int) -> [Float] {
        let scale = Float(bitPattern: UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: dimension, as: UInt32.self)))
        let values = pointer.assumingMemoryBound(to: Int8.self)
        return (0..<dimension).map { Float(values[$0]) * scale }
    }

    @inline(__always)
    static func score(query: UnsafeBufferPointer<Int8>, queryScale: Float, slot: UnsafeRawPointer, dimension: Int) -> Float {
        guard dimension > 0, query.count >= dimension, let qBase = query.baseAddress else { return 0 }
        let qRaw = UnsafeRawPointer(qBase)
        let values = slot.assumingMemoryBound(to: Int8.self)
        let chunks = dimension & ~15
        var acc0 = SIMD8<Int32>.zero
        var acc1 = SIMD8<Int32>.zero
        var index = 0
        while index < chunks {
            let q0 = SIMD8<Int32>(truncatingIfNeeded: qRaw.loadUnaligned(fromByteOffset: index, as: SIMD8<Int8>.self))
            let v0 = SIMD8<Int32>(truncatingIfNeeded: slot.loadUnaligned(fromByteOffset: index, as: SIMD8<Int8>.self))
            acc0 &+= q0 &* v0
            let q1 = SIMD8<Int32>(truncatingIfNeeded: qRaw.loadUnaligned(fromByteOffset: index + 8, as: SIMD8<Int8>.self))
            let v1 = SIMD8<Int32>(truncatingIfNeeded: slot.loadUnaligned(fromByteOffset: index + 8, as: SIMD8<Int8>.self))
            acc1 &+= q1 &* v1
            index += 16
        }
        var sum: Int32 = (acc0 &+ acc1).wrappedSum()
        while index < dimension {
            sum &+= Int32(qBase[index]) &* Int32(values[index])
            index += 1
        }
        let scale = Float(bitPattern: UInt32(littleEndian: slot.loadUnaligned(fromByteOffset: dimension, as: UInt32.self)))
        return Float(sum) * queryScale * scale
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ pointer: UnsafeRawPointer, count: Int) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        let bytes = pointer.assumingMemoryBound(to: UInt8.self)
        for index in 0..<count { crc = table[Int((crc ^ UInt32(bytes[index])) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBytes { checksum($0.baseAddress!, count: $0.count) }
    }
}
