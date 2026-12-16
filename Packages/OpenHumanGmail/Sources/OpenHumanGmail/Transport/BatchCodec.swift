import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct BatchPartRequest: Sendable, Hashable {
    var contentID: String
    var target: String
}

struct BatchPartResponse: Sendable, Hashable {
    var contentID: String?
    var status: Int
    var headers: [String: String]
    var body: Data
}

enum BatchCodec {
    static let endpoint = URL(string: "https://gmail.googleapis.com/batch/gmail/v1")!

    static func makeBoundary() -> String {
        "batch_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    static func contentType(boundary: String) -> String { "multipart/mixed; boundary=\(boundary)" }

    static func body(parts: [BatchPartRequest], boundary: String) -> Data {
        let boundaryUTF8 = Array(boundary.utf8)
        let prefix = [UInt8(ascii: "-"), UInt8(ascii: "-")] + boundaryUTF8 + [0x0D, 0x0A]
        let partHeaderPrefix = Array("Content-Type: application/http\r\nContent-ID: <".utf8)
        let partHeaderSuffix = Array(">\r\n\r\nGET ".utf8)
        let httpTail = Array(" HTTP/1.1\r\n\r\n".utf8)
        var estimated = prefix.count + 2
        for part in parts {
            estimated += prefix.count + partHeaderPrefix.count + part.contentID.utf8.count
                + partHeaderSuffix.count + part.target.utf8.count + httpTail.count
        }
        var out = Data()
        out.reserveCapacity(estimated)
        for part in parts {
            out.append(contentsOf: prefix)
            out.append(contentsOf: partHeaderPrefix)
            out.append(contentsOf: part.contentID.utf8)
            out.append(contentsOf: partHeaderSuffix)
            out.append(contentsOf: part.target.utf8)
            out.append(contentsOf: httpTail)
        }
        let dashes: [UInt8] = [0x2D, 0x2D]
        let closeTail: [UInt8] = [0x2D, 0x2D, 0x0D, 0x0A]
        out.append(contentsOf: dashes)
        out.append(contentsOf: boundaryUTF8)
        out.append(contentsOf: closeTail)
        return out
    }

    static func target(for url: URL) -> String {
        var target = url.path(percentEncoded: true)
        if let query = url.query(percentEncoded: true), !query.isEmpty { target += "?" + query }
        return target
    }

    static func boundary(fromContentType contentType: String) -> String? {
        let pieces = contentType.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let kind = pieces.first?.lowercased(), kind.hasPrefix("multipart/") else { return nil }
        for piece in pieces.dropFirst() {
            guard let eq = piece.firstIndex(of: "=") else { continue }
            guard piece[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == "boundary" else { continue }
            var value = piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            return value.isEmpty ? nil : value
        }
        return nil
    }

    @inline(__always)
    private static func findNewline(in bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Int {
        let len = end - start
        guard len > 0, let base = bytes.baseAddress else { return end }
        #if canImport(Darwin) || canImport(Glibc)
        guard let hit = memchr(base.advanced(by: start), 0x0A, len) else { return end }
        return UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
        #else
        var i = start
        while i < end {
            if bytes[i] == 0x0A { return i }
            i += 1
        }
        return end
        #endif
    }

    static func parse(contentType: String?, body: Data) -> [BatchPartResponse]? {
        body.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            let boundary = contentType.flatMap(boundary(fromContentType:)) ?? sniffBoundary(bytes)
            guard let boundary else { return nil }
            let delimiter = Array("--\(boundary)".utf8)
            let delimCount = delimiter.count
            let close = delimiter + [0x2D, 0x2D]
            let closeCount = close.count

            var ranges: [Range<Int>] = []
            var partStart: Int?
            var closed = false
            var lineStart = 0
            while lineStart < count {
                let newline = findNewline(in: bytes, from: lineStart, to: count)
                var end = newline
                while end > lineStart {
                    let prev = bytes[end - 1]
                    if prev == 0x0D || prev == 0x20 || prev == 0x09 {
                        end -= 1
                    } else {
                        break
                    }
                }
                let lineLen = end - lineStart
                if lineLen == delimCount || lineLen == closeCount,
                   bytes[lineStart] == 0x2D, bytes[lineStart + 1] == 0x2D {
                    let line = bytes[lineStart..<end]
                    let isClose = lineLen == closeCount && line.elementsEqual(close)
                    if isClose || (lineLen == delimCount && line.elementsEqual(delimiter)) {
                        if let start = partStart { ranges.append(start..<lineStart) }
                        partStart = isClose ? nil : min(newline + 1, count)
                        if isClose { closed = true; break }
                    }
                }
                lineStart = newline + 1
            }
            if let start = partStart, !closed { ranges.append(start..<count) }
            guard !ranges.isEmpty || closed else { return nil }
            var responses: [BatchPartResponse] = []
            responses.reserveCapacity(ranges.count)
            for range in ranges {
                if let parsed = parsePart(bytes, trimTerminator(bytes, range)) {
                    responses.append(parsed)
                }
            }
            return responses
        }
    }

    private static func sniffBoundary(_ bytes: UnsafeBufferPointer<UInt8>) -> String? {
        let count = bytes.count
        var lineStart = 0
        while lineStart < count {
            let newline = findNewline(in: bytes, from: lineStart, to: count)
            let line = String(decoding: bytes[lineStart..<newline], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("--"), line.count > 2 {
                return line.hasSuffix("--") && line.count > 4 ? String(line.dropFirst(2).dropLast(2)) : String(line.dropFirst(2))
            }
            if !line.isEmpty { return nil }
            lineStart = newline + 1
        }
        return nil
    }

    private static func trimTerminator(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Range<Int> {
        var end = range.upperBound
        if end > range.lowerBound, bytes[end - 1] == 0x0A { end -= 1 }
        if end > range.lowerBound, bytes[end - 1] == 0x0D { end -= 1 }
        return range.lowerBound..<end
    }

    private static func head(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> (lines: [String], rest: Range<Int>) {
        var lines: [String] = []
        var lineStart = range.lowerBound
        while lineStart < range.upperBound {
            let newline = findNewline(in: bytes, from: lineStart, to: range.upperBound)
            var end = newline
            if end > lineStart, bytes[end - 1] == 0x0D { end -= 1 }
            if end == lineStart { return (lines, min(newline + 1, range.upperBound)..<range.upperBound) }
            lines.append(String(decoding: bytes[lineStart..<end], as: UTF8.self))
            lineStart = newline + 1
        }
        return (lines, range.upperBound..<range.upperBound)
    }

    private static func headers(_ lines: ArraySlice<String>) -> [String: String] {
        var out: [String: String] = [:]
        out.reserveCapacity(lines.count)
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), line.first != " ", line.first != "\t" else { continue }
            out[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    private static func parsePart(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> BatchPartResponse? {
        var range = range
        while range.lowerBound < range.upperBound, bytes[range.lowerBound] == 0x0A || bytes[range.lowerBound] == 0x0D {
            range = (range.lowerBound + 1)..<range.upperBound
        }
        let outer = head(bytes, range)
        let outerHeaders = headers(outer.lines[...])
        var inner = outer.rest
        while inner.lowerBound < inner.upperBound, bytes[inner.lowerBound] == 0x0A || bytes[inner.lowerBound] == 0x0D {
            inner = (inner.lowerBound + 1)..<inner.upperBound
        }
        let inside = head(bytes, inner)
        guard let statusLine = inside.lines.first else { return nil }
        let words = statusLine.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count >= 2, words[0].hasPrefix("HTTP/"), let status = Int(words[1]) else { return nil }
        let innerHeaders = headers(inside.lines.dropFirst())
        var body = inside.rest
        if let length = innerHeaders["content-length"].flatMap({ Int($0) }), length >= 0, length < body.count {
            body = body.lowerBound..<(body.lowerBound + length)
        }
        let bodyData: Data
        if body.isEmpty || bytes.baseAddress == nil {
            bodyData = Data()
        } else {
            bodyData = Data(bytes: bytes.baseAddress!.advanced(by: body.lowerBound), count: body.count)
        }
        return BatchPartResponse(contentID: outerHeaders["content-id"].map(normalize), status: status,
                                 headers: innerHeaders, body: bodyData)
    }

    static func normalize(_ contentID: String) -> String {
        var id = contentID.trimmingCharacters(in: .whitespaces)
        if id.hasPrefix("<"), id.hasSuffix(">") { id = String(id.dropFirst().dropLast()) }
        if id.hasPrefix("response-") { id = String(id.dropFirst("response-".count)) }
        return id
    }
}
