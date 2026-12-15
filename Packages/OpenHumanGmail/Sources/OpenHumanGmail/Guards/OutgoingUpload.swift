import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct MediaType: Equatable {
    var type: String
    var parameters: [String: String]

    init?(_ value: String) {
        let pieces = value.split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = pieces.first, !first.isEmpty, first.contains("/"), !first.contains(" ") else { return nil }
        type = first.lowercased()
        var parameters: [String: String] = [:]
        for piece in pieces.dropFirst() where !piece.isEmpty {
            guard let eq = piece.firstIndex(of: "=") else { return nil }
            let name = piece[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var v = piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") { v = String(v.dropFirst().dropLast()) }
            guard !name.isEmpty, parameters[name] == nil else { return nil }
            parameters[name] = v
        }
        self.parameters = parameters
    }
}

struct Upload {
    var metadata: Data
    var message: Data

    struct Refusal: Error, Equatable, CustomStringConvertible {
        var text: String
        init(_ text: String) { self.text = text }
        var description: String { text }
    }

    static func parse(_ request: HTTPRequest) -> Result<Upload, Refusal> {
        guard let contentType = ReadOnlyTransport.header("content-type", in: request.headers),
              let media = MediaType(contentType), media.type == "multipart/related",
              let boundary = media.parameters["boundary"], !boundary.isEmpty, boundary.utf8.count <= 70 else {
            return .failure(.init("body is not multipart/related with a boundary"))
        }
        guard let body = request.body, !body.isEmpty else { return .failure(.init("empty body")) }
        return body.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            let open = Array("--\(boundary)\r\n".utf8)
            guard count >= open.count, bytes[0..<open.count].elementsEqual(open) else {
                return .failure(.init("body does not start with the boundary"))
            }
            let delimiter = Array("\r\n--\(boundary)".utf8)
            let hits = occurrences(of: delimiter, in: bytes, range: open.count..<count, maxCount: 3)
            guard hits.count == 2 else { return .failure(.init("expected exactly two parts and the boundary nowhere else")) }
            let separatorEnd = hits[0] + delimiter.count
            guard separatorEnd + 2 <= hits[1], bytes[separatorEnd] == 0x0D, bytes[separatorEnd + 1] == 0x0A else {
                return .failure(.init("malformed part delimiter"))
            }
            let closeEnd = hits[1] + delimiter.count
            let tailLen = count - closeEnd
            let validTail = (tailLen == 2 && bytes[closeEnd] == 0x2D && bytes[closeEnd + 1] == 0x2D)
                || (tailLen == 4 && bytes[closeEnd] == 0x2D && bytes[closeEnd + 1] == 0x2D
                    && bytes[closeEnd + 2] == 0x0D && bytes[closeEnd + 3] == 0x0A)
            guard validTail else {
                return .failure(.init("content after the close delimiter, or no close delimiter"))
            }
            let marker = Array("--\(boundary)".utf8)
            guard occurrences(of: marker, in: bytes, range: 0..<count, maxCount: 4).count == 3 else {
                return .failure(.init("the boundary occurs inside a part"))
            }
            let firstRange = open.count..<hits[0]
            let secondRange = (separatorEnd + 2)..<hits[1]
            switch (part(bytes, range: firstRange, expecting: "application/json"),
                    part(bytes, range: secondRange, expecting: "message/rfc822")) {
            case (.success(let metaRange), .success(let messageRange)):
                let metaData = sliceData(bytes, range: metaRange)
                let msgData = sliceData(bytes, range: messageRange)
                return .success(Upload(metadata: metaData, message: msgData))
            case (.failure(let reason), _): return .failure(.init("metadata part: \(reason.text)"))
            case (_, .failure(let reason)): return .failure(.init("message part: \(reason.text)"))
            }
        }
    }

    private static func sliceData(_ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> Data {
        guard !range.isEmpty, let base = bytes.baseAddress else { return Data() }
        return Data(bytes: base.advanced(by: range.lowerBound), count: range.count)
    }

    private static let crlfCRLF: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A]

    private static func part(_ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>,
                             expecting type: String) -> Result<Range<Int>, Refusal> {
        guard let end = firstOccurrence(of: crlfCRLF, in: bytes, range: range) else {
            return .failure(.init("no blank line after the part headers"))
        }
        let head = String(decoding: bytes[range.lowerBound..<end], as: UTF8.self)
        var contentType: MediaType?
        for line in head.components(separatedBy: "\r\n") {
            guard let first = line.first, first != " ", first != "\t", let colon = line.firstIndex(of: ":") else {
                return .failure(.init("malformed part header"))
            }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "content-type":
                guard contentType == nil, let media = MediaType(value) else {
                    return .failure(.init("repeated or malformed Content-Type"))
                }
                contentType = media
            case "content-transfer-encoding":
                guard ["7bit", "8bit", "binary"].contains(value.lowercased()) else {
                    return .failure(.init("Content-Transfer-Encoding cannot be inspected"))
                }
            default:
                return .failure(.init("part header \(isPlainName(name) ? name : "<non-id>") is not allowed"))
            }
        }
        guard contentType?.type == type else { return .failure(.init("Content-Type is not \(type)")) }
        return .success((end + crlfCRLF.count)..<range.upperBound)
    }

    private static func isPlainName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 256 else { return false }
        return value.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2D
        }
    }

    static func firstOccurrence(of needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> Int? {
        let hits = occurrences(of: needle, in: haystack, range: range, maxCount: 1)
        return hits.first
    }

    static func occurrences(of needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>,
                            range: Range<Int>, maxCount: Int = .max) -> [Int] {
        let nCount = needle.count
        guard nCount > 0, range.count >= nCount, let base = haystack.baseAddress else { return [] }
        var out: [Int] = []
        var i = range.lowerBound
        let last = range.upperBound - nCount
        let first = needle[0]
        while i <= last {
            #if canImport(Darwin) || canImport(Glibc)
            guard let hit = memchr(base.advanced(by: i), Int32(first), last - i + 1) else { break }
            let pos = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
            #else
            var pos = i
            while pos <= last, haystack[pos] != first { pos += 1 }
            if pos > last { break }
            #endif
            if haystack[pos..<(pos + nCount)].elementsEqual(needle) {
                out.append(pos)
                if out.count >= maxCount { break }
                i = pos + nCount
            } else {
                i = pos + 1
            }
        }
        return out
    }

    static func occurrences(of needle: [UInt8], in haystack: [UInt8], from start: Int) -> [Int] {
        guard start >= 0, start <= haystack.count else { return [] }
        return haystack.withUnsafeBufferPointer { occurrences(of: needle, in: $0, range: start..<haystack.count) }
    }
}
