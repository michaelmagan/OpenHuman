import Foundation

public enum HTMLText {
    private static let blocks: Set<String> = [
        "p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote",
        "table", "ul", "ol", "hr", "section", "article", "header", "footer",
    ]
    private static let skipped: Set<String> = ["script", "style", "head", "title"]

    public static func extract(_ html: String, maxBytes: Int = 64 * 1024) -> String {
        var mutable = html
        let extracted = mutable.withUTF8 { bytes -> String in
            let count = bytes.count
            guard count > 0 else { return "" }
            var out = [UInt8]()
            out.reserveCapacity(min(count, max(maxBytes, 0) + 1024))
            var i = 0
            var skipUntil: String?
            var runStart = 0

            func flushRun(upTo end: Int) {
                if skipUntil == nil && runStart < end {
                    out.append(contentsOf: bytes[runStart..<end])
                }
            }

            while i < count {
                let b = bytes[i]
                if b == UInt8(ascii: "<") {
                    flushRun(upTo: i)
                    if i + 3 < count,
                       bytes[i + 1] == UInt8(ascii: "!"),
                       bytes[i + 2] == UInt8(ascii: "-"),
                       bytes[i + 3] == UInt8(ascii: "-") {
                        var j = i + 4
                        while j + 2 < count,
                              !(bytes[j] == UInt8(ascii: "-") && bytes[j + 1] == UInt8(ascii: "-") && bytes[j + 2] == UInt8(ascii: ">")) {
                            j += 1
                        }
                        i = min(count, j + 3)
                        runStart = i
                        continue
                    }
                    var j = i + 1
                    while j < count, bytes[j] != UInt8(ascii: ">") { j += 1 }
                    let tagStart = i + 1
                    let tagEnd = min(j, count)
                    i = min(count, j + 1)
                    runStart = i

                    let closing = tagStart < tagEnd && bytes[tagStart] == UInt8(ascii: "/")
                    let selfClosing = tagStart < tagEnd && bytes[tagEnd - 1] == UInt8(ascii: "/")
                    var nameStart = tagStart
                    while nameStart < tagEnd, bytes[nameStart] == UInt8(ascii: "/") { nameStart += 1 }
                    var nameEnd = nameStart
                    var asciiOnly = true
                    while nameEnd < tagEnd {
                        let c = bytes[nameEnd]
                        if (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) {
                            nameEnd += 1
                        } else {
                            if c >= 0x80 { asciiOnly = false }
                            break
                        }
                    }
                    let name: String
                    if asciiOnly && nameStart < nameEnd {
                        let len = nameEnd - nameStart
                        var lower = [UInt8]()
                        lower.reserveCapacity(len)
                        var k = nameStart
                        while k < nameEnd {
                            let c = bytes[k]
                            lower.append((c >= 0x41 && c <= 0x5A) ? (c | 0x20) : c)
                            k += 1
                        }
                        name = String(decoding: lower, as: UTF8.self)
                    } else if !asciiOnly {
                        let rawTag = String(decoding: bytes[tagStart..<tagEnd], as: UTF8.self)
                        name = rawTag.drop(while: { $0 == "/" }).prefix(while: { $0.isLetter || $0.isNumber }).lowercased()
                    } else {
                        name = ""
                    }

                    if let waiting = skipUntil {
                        if closing && name == waiting { skipUntil = nil }
                        continue
                    }
                    if !closing && skipped.contains(name) && !selfClosing { skipUntil = name; continue }
                    if blocks.contains(name), !out.isEmpty {
                        let lastIsNewline = out.last == 0x0A && (out.count < 2 || out[out.count - 2] != 0x0D)
                        if !lastIsNewline { out.append(0x0A) }
                    }
                    continue
                }
                if skipUntil != nil {
                    i += 1
                    runStart = i
                    continue
                }
                if b == UInt8(ascii: "&") {
                    var j = i + 1
                    var asciiEntity = true
                    while j < count, j - i <= 10 {
                        let c = bytes[j]
                        if c == UInt8(ascii: ";") || c == UInt8(ascii: "&") || c == 0x20 { break }
                        if c >= 0x80 { asciiEntity = false; break }
                        j += 1
                    }
                    if asciiEntity, j < count, bytes[j] == UInt8(ascii: ";"), j > i + 1,
                       let decoded = entity(String(decoding: bytes[(i + 1)..<j], as: UTF8.self)) {
                        flushRun(upTo: i)
                        out.append(contentsOf: decoded.utf8)
                        i = j + 1
                        runStart = i
                        continue
                    }
                }
                i += 1
            }
            flushRun(upTo: count)
            return String(decoding: out, as: UTF8.self)
        }
        return truncate(collapse(extracted), maxBytes: maxBytes)
    }

    static func entity(_ body: String) -> String? {
        switch body {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "mdash": return "—"
        case "ndash": return "–"
        case "hellip": return "…"
        case "rsquo": return "’"
        case "lsquo": return "‘"
        case "rdquo": return "”"
        case "ldquo": return "“"
        case "copy": return "©"
        default:
            if body.hasPrefix("#x") || body.hasPrefix("#X"), let v = UInt32(body.dropFirst(2), radix: 16),
               let s = Unicode.Scalar(v) { return String(s) }
            if body.hasPrefix("#"), let v = UInt32(body.dropFirst()), let s = Unicode.Scalar(v) { return String(s) }
            return nil
        }
    }

    static func collapse(_ text: String) -> String {
        var mutable = text
        return mutable.withUTF8 { bytes in
            let count = bytes.count
            guard count > 0 else { return "" }
            var out = [UInt8]()
            out.reserveCapacity(count)
            var hasEmittedLine = false
            var pendingBlankLine = false
            var pos = 0

            while pos <= count {
                let lineStart = pos
                while pos < count {
                    if bytes[pos] == 0x0A && (pos == lineStart || bytes[pos - 1] != 0x0D) { break }
                    pos += 1
                }
                let lineEnd = pos
                let hadNewline = pos < count
                if hadNewline { pos += 1 }

                // Collapse horizontal whitespace within [lineStart..<lineEnd]
                var i = lineStart
                var lineHasContent = false
                var pendingSpace = false
                while i < lineEnd {
                    let c = bytes[i]
                    if c == 0x20 || c == 0x09 || (c == 0x0D && (i + 1 >= lineEnd || bytes[i + 1] != 0x0A)) {
                        if lineHasContent { pendingSpace = true }
                        i += 1
                        continue
                    }
                    if c == 0xC2, i + 1 < lineEnd, bytes[i + 1] == 0xA0 {
                        if lineHasContent { pendingSpace = true }
                        i += 2
                        continue
                    }
                    if !lineHasContent {
                        if hasEmittedLine {
                            out.append(0x0A)
                            if pendingBlankLine { out.append(0x0A) }
                        }
                        hasEmittedLine = true
                        pendingBlankLine = false
                        lineHasContent = true
                    } else if pendingSpace {
                        out.append(0x20)
                        pendingSpace = false
                    }
                    out.append(c)
                    i += 1
                }
                if !lineHasContent && hasEmittedLine {
                    pendingBlankLine = true
                }
                if !hadNewline { break }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    static func truncate(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        var used = 0
        var cut = text.startIndex
        while cut < text.endIndex {
            let next = text.index(after: cut)
            let n = text.utf8.distance(from: cut, to: next)
            if used + n > maxBytes { break }
            used += n
            cut = next
        }
        return String(text[..<cut])
    }
}
