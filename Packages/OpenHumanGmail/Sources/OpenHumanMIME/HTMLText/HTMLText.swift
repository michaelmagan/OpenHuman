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
            var hidden = HiddenRegion()
            var runStart = 0

            func flushRun(upTo end: Int) {
                if skipUntil == nil && !hidden.isActive && runStart < end {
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
                    if hidden.isActive {
                        if closing ? hidden.close(name) : hidden.open(name, selfClosing: selfClosing) { continue }
                    }
                    if !closing && skipped.contains(name) && !selfClosing { skipUntil = name; continue }
                    if !closing, !name.isEmpty, nameEnd < tagEnd, mayHide(bytes, nameEnd, tagEnd),
                       HiddenMarkup.isHidden(HTMLQuote.parseAttributes(String(decoding: bytes[nameEnd..<tagEnd], as: UTF8.self))) {
                        if !selfClosing && !HiddenMarkup.voidElements.contains(name) { hidden.begin(name) }
                        continue
                    }
                    if blocks.contains(name), !out.isEmpty {
                        let lastIsNewline = out.last == 0x0A && (out.count < 2 || out[out.count - 2] != 0x0D)
                        if !lastIsNewline { out.append(0x0A) }
                    }
                    continue
                }
                if skipUntil != nil || hidden.isActive {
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

    // Cheap byte filter before parsing attributes: every hiding rule mentions one of these words
    private static let hidingWords: [[UInt8]] = [Array("none".utf8), Array("hidden".utf8), Array("opacity".utf8)]

    private static func mayHide(_ bytes: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Bool {
        var i = start
        while i < end {
            let c = bytes[i] | 0x20
            if c == 0x6E || c == 0x68 || c == 0x6F {
                for needle in hidingWords where needle[0] == c && i + needle.count <= end {
                    var k = 1
                    while k < needle.count, bytes[i + k] | 0x20 == needle[k] { k += 1 }
                    if k == needle.count { return true }
                }
            }
            i += 1
        }
        return false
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

// Markup a reader never shows: the `hidden` attribute and inline styles that hide an element
enum HiddenMarkup {
    static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
    ]

    struct Declaration: Equatable {
        let property: String
        let value: String
        let important: Bool
    }

    static func isHidden(_ attrs: [(name: String, value: String?)]) -> Bool {
        if attrs.contains(where: { $0.name == "hidden" }) { return true }
        guard let style = attrs.last(where: { $0.name == "style" })?.value else { return false }
        return hides(declarations(style))
    }

    static func hides(_ decls: [Declaration]) -> Bool {
        var display: String?, visibility: String?, opacity: String?, overflow: String?, height: String?, maxHeight: String?
        for d in decls {
            switch d.property {
            case "display": display = d.value
            case "visibility": visibility = d.value
            case "opacity": opacity = d.value
            case "overflow", "overflow-y": overflow = d.value
            case "height": height = d.value
            case "max-height": maxHeight = d.value
            default: break
            }
        }
        if display == "none" { return true }
        if visibility == "hidden" || visibility == "collapse" { return true }
        if let opacity, isZero(opacity) { return true }
        if overflow == "hidden", height.map(isZero) == true || maxHeight.map(isZero) == true { return true }
        return false
    }

    static func isZero(_ value: String) -> Bool {
        let number = value.prefix { $0.isNumber || $0 == "." || $0 == "-" || $0 == "+" }
        guard !number.isEmpty, let v = Double(number) else { return false }
        let unit = value.dropFirst(number.count)
        return v == 0 && unit.allSatisfy { $0.isLetter || $0 == "%" }
    }

    static func declarations(_ style: String) -> [Declaration] {
        splitTopLevel(style, separator: ";").compactMap { raw in
            guard let colon = raw.firstIndex(of: ":") else { return nil }
            let property = raw[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var important = false
            if let bang = value.range(of: "!", options: .backwards),
               value[bang.upperBound...].trimmingCharacters(in: .whitespaces) == "important" {
                important = true
                value = value[..<bang.lowerBound].trimmingCharacters(in: .whitespaces)
            }
            guard !property.isEmpty else { return nil }
            return Declaration(property: property, value: value, important: important)
        }
    }

    // Splits CSS text at `separator`, ignoring separators inside quotes, parentheses and brackets
    static func splitTopLevel(_ s: String, separator: Unicode.Scalar) -> [String] {
        var parts: [String] = []
        var current = String.UnicodeScalarView()
        var depth = 0
        var quote: Unicode.Scalar?
        for c in s.unicodeScalars {
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "(" || c == "[" {
                depth += 1
            } else if c == ")" || c == "]" {
                depth = max(0, depth - 1)
            } else if c == separator && depth == 0 {
                parts.append(String(current))
                current = String.UnicodeScalarView()
                continue
            }
            current.append(c)
        }
        parts.append(String(current))
        return parts
    }
}

// Tracks the elements inside a hidden element so the text after its end tag is shown again. Elements whose end tag
// is optional (p, li, td, ...) end the way a browser ends them: at the next sibling or when a container closes.
struct HiddenRegion {
    private var stack: [String] = []

    var isActive: Bool { !stack.isEmpty }

    mutating func begin(_ name: String) { stack = [name] }

    // True when the tag belongs to the hidden content; false when it ended the region and must be handled normally
    mutating func open(_ name: String, selfClosing: Bool) -> Bool {
        while let top = stack.last, Self.closesImplicitly(top, incoming: name) { stack.removeLast() }
        guard !stack.isEmpty else { return false }
        // Past the cap, deeper elements are not tracked, which keeps hostile nesting linear
        if !selfClosing && !HiddenMarkup.voidElements.contains(name) && stack.count < 256 { stack.append(name) }
        return true
    }

    // True when the end tag belongs to the hidden content (including the hidden element's own end tag)
    mutating func close(_ name: String) -> Bool {
        if let index = stack.lastIndex(of: name) {
            stack.removeSubrange(index...)
            return true
        }
        if Self.containers.contains(name) {
            stack.removeAll()
            return false
        }
        return true
    }

    private static let containers: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "center", "dd", "details", "div", "dl", "dt", "fieldset",
        "figure", "footer", "form", "header", "html", "li", "main", "nav", "ol", "p", "section", "table", "tbody", "td",
        "tfoot", "th", "thead", "tr", "ul",
    ]

    private static let paragraphClosers: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "details", "div", "dl", "fieldset", "figure", "footer",
        "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "main", "nav", "ol", "p", "pre", "section", "table",
        "ul",
    ]

    private static func closesImplicitly(_ top: String, incoming: String) -> Bool {
        switch top {
        case "p": return paragraphClosers.contains(incoming)
        case "li": return incoming == "li"
        case "dt", "dd": return incoming == "dt" || incoming == "dd"
        case "td", "th": return ["td", "th", "tr", "tbody", "thead", "tfoot"].contains(incoming)
        case "tr": return ["tr", "tbody", "thead", "tfoot"].contains(incoming)
        case "option": return incoming == "option" || incoming == "optgroup"
        default: return false
        }
    }
}
