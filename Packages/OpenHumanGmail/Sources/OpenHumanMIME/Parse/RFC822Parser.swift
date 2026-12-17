import Foundation
import OpenHumanCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum RFC822 {
    static let maxInputBytes = 64 * 1024 * 1024
    static let maxDepth = 24
    static let maxParts = 2000
    static let maxHeaders = 1000
    static let maxHeaderValueBytes = 64 * 1024

    struct Part: Sendable {
        var partID: String
        var mimeType: String
        var filename: String?
        var headers: [MIMEHeaderField]
        var rawData: Data?
        var parts: [Part]
    }

    struct State {
        var parts = 0
        var warnings: [String] = []
        mutating func warn(_ w: String) { if !warnings.contains(w), warnings.count < 50 { warnings.append(w) } }
    }

    @inline(__always)
    static func findByte(_ target: UInt8, in b: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Int {
        let len = end - start
        guard len > 0, let base = b.baseAddress else { return end }
        #if canImport(Darwin) || canImport(Glibc)
        guard let hit = memchr(base.advanced(by: start), Int32(target), len) else { return end }
        return UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
        #else
        var i = start
        while i < end {
            if b[i] == target { return i }
            i += 1
        }
        return end
        #endif
    }

    static func parseHeaders(_ b: [UInt8], _ start: Int, _ end: Int, _ state: inout State)
        -> (fields: [MIMEHeaderField], bodyStart: Int)
    {
        b.withUnsafeBufferPointer { parseHeaders($0, start, end, &state) }
    }

    static func parseHeaders(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ state: inout State)
        -> (fields: [MIMEHeaderField], bodyStart: Int)
    {
        var fields: [MIMEHeaderField] = []
        var pos = start
        var currentName: String?
        var currentValue = [UInt8]()
        func flush() {
            if let name = currentName {
                fields.append(MIMEHeaderField(name: name, value: string(currentValue).trimmingCharacters(in: .whitespaces)))
            }
            currentName = nil
            currentValue.removeAll(keepingCapacity: true)
        }
        while pos < end {
            let eol = findByte(0x0A, in: b, from: pos, to: end)
            var lineEnd = eol
            if lineEnd > pos, b[lineEnd - 1] == 0x0D { lineEnd -= 1 }
            let next = min(end, eol + 1)
            if lineEnd == pos {
                flush()
                return (fields, next)
            }
            if b[pos] == 0x20 || b[pos] == 0x09 {
                if currentName != nil, currentValue.count < maxHeaderValueBytes {
                    let remaining = maxHeaderValueBytes - currentValue.count
                    let copyEnd = min(lineEnd, pos + remaining)
                    currentValue.append(contentsOf: b[pos..<copyEnd])
                }
            } else {
                flush()
                if fields.count >= maxHeaders {
                    state.warn("too many headers; rest ignored")
                    pos = next
                    while pos < end {
                        let e = findByte(0x0A, in: b, from: pos, to: end)
                        let blank = e == pos || (e == pos + 1 && b[pos] == 0x0D)
                        pos = min(end, e + 1)
                        if blank { return (fields, pos) }
                    }
                    return (fields, end)
                }
                let colon = findByte(UInt8(ascii: ":"), in: b, from: pos, to: lineEnd)
                if colon < lineEnd, colon > pos {
                    var validName = true
                    var idx = pos
                    while idx < colon {
                        let ch = b[idx]
                        if ch <= 0x20 || ch == 0x7F { validName = false; break }
                        idx += 1
                    }
                    if validName {
                        currentName = String(decoding: b[pos..<colon], as: UTF8.self)
                        let valStart = colon + 1
                        let valEnd = min(lineEnd, valStart + maxHeaderValueBytes)
                        currentValue.append(contentsOf: b[valStart..<valEnd])
                    } else {
                        state.warn("malformed header line skipped")
                    }
                } else {
                    state.warn("malformed header line skipped")
                }
            }
            pos = next
        }
        flush()
        return (fields, end)
    }

    // Raw 8-bit header bytes that are not UTF-8 are read as windows-1252, as browsers read Latin-1, so curly quotes
    // and dashes from Western mailers do not become C1 control characters
    static func string(_ bytes: [UInt8]) -> String {
        if let s = String(bytes: bytes, encoding: .utf8) { return s }
        return CharsetDecoder.windows1252(Data(bytes))
    }

    static func value(_ fields: [MIMEHeaderField], _ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    static func buildPart(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, depth: Int, partID: String,
                          state: inout State) -> Part {
        state.parts += 1
        let (fields, bodyStart) = parseHeaders(b, start, end, &state)
        let ctValue = value(fields, "Content-Type") ?? "text/plain; charset=us-ascii"
        let ct = ContentType.parse(ctValue)
        let type = ct.type.contains("/") ? ct.type : "text/plain"
        let cte = value(fields, "Content-Transfer-Encoding")

        var filename: String?
        if let disposition = value(fields, "Content-Disposition") {
            filename = ContentType.parse(disposition).params["filename"]
        }
        if filename == nil { filename = ct.params["name"] }
        filename = filename.map { HeaderDecoder.decode($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        if filename?.isEmpty == true { filename = nil }

        func leaf(_ mime: String, decodeTransfer: Bool) -> Part {
            let clampedEnd = max(bodyStart, end)
            let count = clampedEnd - bodyStart
            let slice = UnsafeBufferPointer(start: b.baseAddress?.advanced(by: bodyStart), count: count)
            let decoded = decodeTransfer ? TransferEncoding.decode(slice, encoding: cte)
                                         : (count > 0 && slice.baseAddress != nil ? Data(bytes: slice.baseAddress!, count: count) : Data())
            return Part(partID: partID, mimeType: mime, filename: filename, headers: fields, rawData: decoded, parts: [])
        }

        if type.hasPrefix("multipart/") {
            if depth >= maxDepth {
                state.warn("multipart nesting too deep; treated as opaque")
                return leaf("application/octet-stream", decodeTransfer: false)
            }
            guard let boundary = ct.params["boundary"], !boundary.isEmpty, boundary.utf8.count <= 200 else {
                state.warn("multipart without boundary")
                return leaf("text/plain", decodeTransfer: true)
            }
            let ranges = splitMultipart(b, bodyStart, end, boundary: Array(boundary.utf8), state: &state)
            if ranges.isEmpty {
                state.warn("multipart without parts")
                return leaf("text/plain", decodeTransfer: true)
            }
            var children: [Part] = []
            children.reserveCapacity(min(ranges.count, max(0, maxParts - state.parts)))
            for (i, r) in ranges.enumerated() {
                if state.parts >= maxParts { state.warn("too many parts; rest ignored"); break }
                let id = partID.isEmpty ? "\(i)" : "\(partID).\(i)"
                children.append(buildPart(b, r.lowerBound, r.upperBound, depth: depth + 1, partID: id, state: &state))
            }
            return Part(partID: partID, mimeType: type, filename: nil, headers: fields, rawData: nil, parts: children)
        }
        return leaf(type, decodeTransfer: true)
    }

    static func splitMultipart(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, boundary: [UInt8],
                               state: inout State) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var pos = start
        var partStart: Int?
        var closed = false
        let delimiter = [UInt8(ascii: "-"), UInt8(ascii: "-")] + boundary
        let delimCount = delimiter.count
        while pos < end {
            let eol = findByte(0x0A, in: b, from: pos, to: end)
            var lineEnd = eol
            if lineEnd > pos, b[lineEnd - 1] == 0x0D { lineEnd -= 1 }
            if lineEnd - pos >= delimCount,
               b[pos] == 0x2D, b[pos + 1] == 0x2D,
               b[pos..<(pos + delimCount)].elementsEqual(delimiter) {
                var rest = pos + delimCount
                var isClose = false
                if rest + 1 < lineEnd, b[rest] == UInt8(ascii: "-"), b[rest + 1] == UInt8(ascii: "-") {
                    isClose = true
                    rest += 2
                }
                var onlySpaces = true
                var idx = rest
                while idx < lineEnd {
                    let ch = b[idx]
                    if ch != 0x20 && ch != 0x09 { onlySpaces = false; break }
                    idx += 1
                }
                if onlySpaces {
                    if let ps = partStart {
                        var pe = pos
                        if pe > ps, b[pe - 1] == 0x0A { pe -= 1 }
                        if pe > ps, b[pe - 1] == 0x0D { pe -= 1 }
                        ranges.append(ps..<max(ps, pe))
                    }
                    if isClose { closed = true; partStart = nil; break }
                    partStart = min(end, eol + 1)
                }
            }
            pos = min(end, eol + 1)
        }
        if !closed, let ps = partStart {
            state.warn("multipart not terminated")
            ranges.append(ps..<end)
        }
        return ranges
    }
}
