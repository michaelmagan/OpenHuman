import Foundation

enum SearchTextNormalizer {
    static let maxBodyBytes = 32 * 1024
    static let quoteDropMinimum = 200

    static func normalizeBody(_ text: String) -> String {
        if isASCII(text) {
            guard hasQuotedASCIILine(text) else { return collapseASCII(text, maxBytes: maxBodyBytes) }
            let lines = splitLines(text)
            let unquoted = collapseASCII(lines.filter { !isQuoted($0) }.joined(separator: "\n"), maxBytes: Int.max)
            let body = unquoted.utf8.count >= quoteDropMinimum ? unquoted : collapseASCII(text, maxBytes: maxBodyBytes)
            return cap(body, maxBytes: maxBodyBytes)
        }
        let clean = stripInvisible(text.precomposedStringWithCanonicalMapping)
        guard clean.utf8.contains(UInt8(ascii: ">")) else {
            return cap(collapse(clean), maxBytes: maxBodyBytes)
        }
        let lines = splitLines(clean)
        guard lines.contains(where: isQuoted) else {
            return cap(collapse(clean), maxBytes: maxBodyBytes)
        }
        let unquoted = collapse(lines.filter { !isQuoted($0) }.joined(separator: "\n"))
        let body = unquoted.count >= quoteDropMinimum ? unquoted : collapse(lines.joined(separator: "\n"))
        return cap(body, maxBytes: maxBodyBytes)
    }

    static func normalizeField(_ text: String) -> String {
        if isASCII(text) {
            return collapseASCII(text, maxBytes: maxBodyBytes)
        }
        return cap(collapse(stripInvisible(text.precomposedStringWithCanonicalMapping)), maxBytes: maxBodyBytes)
    }

    static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x061C, 0x180E, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF:
            return true
        default:
            return false
        }
    }

    private static func isASCII(_ text: String) -> Bool {
        text.utf8.allSatisfy { $0 < 0x80 }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    private static func isASCIINewline(_ byte: UInt8) -> Bool {
        byte >= 0x0A && byte <= 0x0D
    }

    private static func hasQuotedASCIILine(_ text: String) -> Bool {
        guard text.utf8.contains(UInt8(ascii: ">")) else { return false }
        var atLineStart = true
        for byte in text.utf8 {
            if isASCIINewline(byte) {
                atLineStart = true
            } else if atLineStart {
                if byte == 0x20 || byte == 0x09 {
                    continue
                }
                if byte == UInt8(ascii: ">") { return true }
                atLineStart = false
            }
        }
        return false
    }

    private static func collapseASCII(_ text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        if utf8.count <= maxBytes {
            var alreadyClean = true
            var previousSpace = true
            for byte in utf8 {
                if byte == 0x20 {
                    if previousSpace { alreadyClean = false; break }
                    previousSpace = true
                } else if byte >= 0x09 && byte <= 0x0D {
                    alreadyClean = false
                    break
                } else {
                    previousSpace = false
                }
            }
            if alreadyClean && (!previousSpace || utf8.isEmpty) { return text }
        }
        var out: [UInt8] = []
        out.reserveCapacity(min(utf8.count, maxBytes))
        var pendingSpace = false
        for byte in utf8 {
            if isASCIIWhitespace(byte) {
                pendingSpace = !out.isEmpty
            } else {
                if pendingSpace {
                    if out.count >= maxBytes { break }
                    out.append(0x20)
                    pendingSpace = false
                }
                if out.count >= maxBytes { break }
                out.append(byte)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func stripInvisible(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isInvisible) else { return text }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.lazy.filter { !isInvisible($0) })
        return String(scalars)
    }

    private static func splitLines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false) { $0.isNewline }
    }

    private static func isQuoted(_ line: Substring) -> Bool {
        line.first { !$0.isWhitespace } == ">"
    }

    private static func collapse(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var pendingSpace = false
        for c in text {
            if c.isWhitespace {
                pendingSpace = !out.isEmpty
            } else {
                if pendingSpace { out.append(" "); pendingSpace = false }
                out.append(c)
            }
        }
        return out
    }

    static func cap(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var end = text.startIndex
        for index in text.indices {
            let size = text[index].utf8.count
            if bytes + size > maxBytes { break }
            bytes += size
            end = text.index(after: index)
        }
        return String(text[..<end])
    }
}
