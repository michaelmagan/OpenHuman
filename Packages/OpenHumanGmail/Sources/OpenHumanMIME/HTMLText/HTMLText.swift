import Foundation

public enum HTMLText {
    private static let blocks: Set<String> = [
        "p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote",
        "table", "ul", "ol", "hr", "section", "article", "header", "footer",
    ]
    private static let skipped: Set<String> = ["script", "style", "head", "title"]
    // Elements whose content a head holds as text: markup inside them must not end the head
    private static let headRawText: Set<String> = ["script", "style", "title", "noscript", "template"]
    private static let headEnders: Set<String> = [
        "body", "div", "p", "table", "tr", "td", "span", "a", "img", "br", "center", "font", "b", "i", "u", "strong",
        "em", "ul", "ol", "li", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "hr", "section", "article",
        "header", "footer", "main", "form",
    ]

    public static func extract(_ html: String, maxBytes: Int = 64 * 1024) -> String {
        let extracted = scan(html, reserve: max(maxBytes, 0) + 1024, stopAtVisibleText: false).text
        return truncate(collapse(extracted), maxBytes: maxBytes)
    }

    // True when the HTML shows any text, as `extract` reads it (hidden elements, scripts and styles do not count).
    // Stops at the first visible character.
    static func hasVisibleText(_ html: String) -> Bool {
        scan(html, reserve: 64, stopAtVisibleText: true).found
    }

    // True when the HTML shows text or embeds something visible such as an image
    static func hasVisibleContent(_ html: String) -> Bool {
        if hasVisibleText(html) { return true }
        return mediaMarkers.contains { html.range(of: $0, options: .caseInsensitive) != nil }
    }

    private static let mediaMarkers = [
        "<img", "<svg", "<video", "<audio", "<picture", "<canvas", "<object", "<embed", "<iframe", "<image",
        "background=", "url(",
    ]

    private static func scan(_ html: String, reserve: Int, stopAtVisibleText: Bool) -> (text: String, found: Bool) {
        var mutable = html
        return mutable.withUTF8 { bytes -> (text: String, found: Bool) in
            let count = bytes.count
            guard count > 0 else { return ("", false) }
            var out = [UInt8]()
            out.reserveCapacity(min(count, reserve))
            var i = 0
            var skipUntil: String?
            var resumeHead = false
            var hidden = HiddenRegion()
            var runStart = 0
            var found = false

            func flushRun(upTo end: Int) {
                if skipUntil == nil && !hidden.isActive && runStart < end {
                    if stopAtVisibleText {
                        if isVisible(bytes[runStart..<end]) { found = true }
                    } else {
                        out.append(contentsOf: bytes[runStart..<end])
                    }
                }
            }

            while i < count && !found {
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
                        if closing && name == waiting {
                            skipUntil = resumeHead ? "head" : nil
                            resumeHead = false
                            continue
                        }
                        if waiting == "head", !closing, !selfClosing, headRawText.contains(name) {
                            skipUntil = name
                            resumeHead = true
                            continue
                        }
                        // `</head>` is optional: the body, or a tag only a body holds, ends the head
                        guard waiting == "head", !closing, headEnders.contains(name) else { continue }
                        skipUntil = nil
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
                        if stopAtVisibleText {
                            if isVisible(Array(decoded.utf8)[...]) { found = true }
                        } else {
                            out.append(contentsOf: decoded.utf8)
                        }
                        i = j + 1
                        runStart = i
                        continue
                    }
                }
                i += 1
            }
            if !found { flushRun(upTo: count) }
            return (String(decoding: out, as: UTF8.self), found)
        }
    }

    // Anything but spaces, tabs, line breaks and no-break spaces
    private static func isVisible<C: Collection>(_ bytes: C) -> Bool where C.Element == UInt8, C.Index == Int {
        var i = bytes.startIndex
        while i < bytes.endIndex {
            let c = bytes[i]
            if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C {
                i += 1
            } else if c == 0xC2, i + 1 < bytes.endIndex, bytes[i + 1] == 0xA0 {
                i += 2
            } else {
                return true
            }
        }
        return false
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
        if body == "nbsp" { return " " }
        // A soft hyphen only marks where a word may break
        if body == "shy" { return "" }
        if let v = namedEntities[body], let scalar = Unicode.Scalar(v) { return String(scalar) }
        let code: UInt32?
        if body.hasPrefix("#x") || body.hasPrefix("#X") {
            code = UInt32(body.dropFirst(2), radix: 16)
        } else if body.hasPrefix("#") {
            code = UInt32(body.dropFirst())
        } else {
            return nil
        }
        guard let code, let scalar = Unicode.Scalar(code) else { return nil }
        return code == 0xAD ? "" : String(scalar)
    }

    // The HTML 4 named character references (with `apos`; `lang` and `rang` at their HTML 5 code points). Names are
    // case-sensitive, as in `Eacute` and `eacute`
    private static let namedEntities: [String: UInt32] = [
        "quot": 0x0022, "amp": 0x0026, "apos": 0x0027, "lt": 0x003C, "gt": 0x003E, "iexcl": 0x00A1, "cent": 0x00A2,
        "pound": 0x00A3, "curren": 0x00A4, "yen": 0x00A5, "brvbar": 0x00A6, "sect": 0x00A7, "uml": 0x00A8,
        "copy": 0x00A9, "ordf": 0x00AA, "laquo": 0x00AB, "not": 0x00AC, "shy": 0x00AD, "reg": 0x00AE, "macr": 0x00AF,
        "deg": 0x00B0, "plusmn": 0x00B1, "sup2": 0x00B2, "sup3": 0x00B3, "acute": 0x00B4, "micro": 0x00B5,
        "para": 0x00B6, "middot": 0x00B7, "cedil": 0x00B8, "sup1": 0x00B9, "ordm": 0x00BA, "raquo": 0x00BB,
        "frac14": 0x00BC, "frac12": 0x00BD, "frac34": 0x00BE, "iquest": 0x00BF, "Agrave": 0x00C0, "Aacute": 0x00C1,
        "Acirc": 0x00C2, "Atilde": 0x00C3, "Auml": 0x00C4, "Aring": 0x00C5, "AElig": 0x00C6, "Ccedil": 0x00C7,
        "Egrave": 0x00C8, "Eacute": 0x00C9, "Ecirc": 0x00CA, "Euml": 0x00CB, "Igrave": 0x00CC, "Iacute": 0x00CD,
        "Icirc": 0x00CE, "Iuml": 0x00CF, "ETH": 0x00D0, "Ntilde": 0x00D1, "Ograve": 0x00D2, "Oacute": 0x00D3,
        "Ocirc": 0x00D4, "Otilde": 0x00D5, "Ouml": 0x00D6, "times": 0x00D7, "Oslash": 0x00D8, "Ugrave": 0x00D9,
        "Uacute": 0x00DA, "Ucirc": 0x00DB, "Uuml": 0x00DC, "Yacute": 0x00DD, "THORN": 0x00DE, "szlig": 0x00DF,
        "agrave": 0x00E0, "aacute": 0x00E1, "acirc": 0x00E2, "atilde": 0x00E3, "auml": 0x00E4, "aring": 0x00E5,
        "aelig": 0x00E6, "ccedil": 0x00E7, "egrave": 0x00E8, "eacute": 0x00E9, "ecirc": 0x00EA, "euml": 0x00EB,
        "igrave": 0x00EC, "iacute": 0x00ED, "icirc": 0x00EE, "iuml": 0x00EF, "eth": 0x00F0, "ntilde": 0x00F1,
        "ograve": 0x00F2, "oacute": 0x00F3, "ocirc": 0x00F4, "otilde": 0x00F5, "ouml": 0x00F6, "divide": 0x00F7,
        "oslash": 0x00F8, "ugrave": 0x00F9, "uacute": 0x00FA, "ucirc": 0x00FB, "uuml": 0x00FC, "yacute": 0x00FD,
        "thorn": 0x00FE, "yuml": 0x00FF, "OElig": 0x0152, "oelig": 0x0153, "Scaron": 0x0160, "scaron": 0x0161,
        "Yuml": 0x0178, "fnof": 0x0192, "circ": 0x02C6, "tilde": 0x02DC, "Alpha": 0x0391, "Beta": 0x0392,
        "Gamma": 0x0393, "Delta": 0x0394, "Epsilon": 0x0395, "Zeta": 0x0396, "Eta": 0x0397, "Theta": 0x0398,
        "Iota": 0x0399, "Kappa": 0x039A, "Lambda": 0x039B, "Mu": 0x039C, "Nu": 0x039D, "Xi": 0x039E, "Omicron": 0x039F,
        "Pi": 0x03A0, "Rho": 0x03A1, "Sigma": 0x03A3, "Tau": 0x03A4, "Upsilon": 0x03A5, "Phi": 0x03A6, "Chi": 0x03A7,
        "Psi": 0x03A8, "Omega": 0x03A9, "alpha": 0x03B1, "beta": 0x03B2, "gamma": 0x03B3, "delta": 0x03B4,
        "epsilon": 0x03B5, "zeta": 0x03B6, "eta": 0x03B7, "theta": 0x03B8, "iota": 0x03B9, "kappa": 0x03BA,
        "lambda": 0x03BB, "mu": 0x03BC, "nu": 0x03BD, "xi": 0x03BE, "omicron": 0x03BF, "pi": 0x03C0, "rho": 0x03C1,
        "sigmaf": 0x03C2, "sigma": 0x03C3, "tau": 0x03C4, "upsilon": 0x03C5, "phi": 0x03C6, "chi": 0x03C7,
        "psi": 0x03C8, "omega": 0x03C9, "thetasym": 0x03D1, "upsih": 0x03D2, "piv": 0x03D6, "ensp": 0x2002,
        "emsp": 0x2003, "thinsp": 0x2009, "zwnj": 0x200C, "zwj": 0x200D, "lrm": 0x200E, "rlm": 0x200F, "ndash": 0x2013,
        "mdash": 0x2014, "lsquo": 0x2018, "rsquo": 0x2019, "sbquo": 0x201A, "ldquo": 0x201C, "rdquo": 0x201D,
        "bdquo": 0x201E, "dagger": 0x2020, "Dagger": 0x2021, "bull": 0x2022, "hellip": 0x2026, "permil": 0x2030,
        "prime": 0x2032, "Prime": 0x2033, "lsaquo": 0x2039, "rsaquo": 0x203A, "oline": 0x203E, "frasl": 0x2044,
        "euro": 0x20AC, "image": 0x2111, "weierp": 0x2118, "real": 0x211C, "trade": 0x2122, "alefsym": 0x2135,
        "larr": 0x2190, "uarr": 0x2191, "rarr": 0x2192, "darr": 0x2193, "harr": 0x2194, "crarr": 0x21B5, "lArr": 0x21D0,
        "uArr": 0x21D1, "rArr": 0x21D2, "dArr": 0x21D3, "hArr": 0x21D4, "forall": 0x2200, "part": 0x2202,
        "exist": 0x2203, "empty": 0x2205, "nabla": 0x2207, "isin": 0x2208, "notin": 0x2209, "ni": 0x220B,
        "prod": 0x220F, "sum": 0x2211, "minus": 0x2212, "lowast": 0x2217, "radic": 0x221A, "prop": 0x221D,
        "infin": 0x221E, "ang": 0x2220, "and": 0x2227, "or": 0x2228, "cap": 0x2229, "cup": 0x222A, "int": 0x222B,
        "there4": 0x2234, "sim": 0x223C, "cong": 0x2245, "asymp": 0x2248, "ne": 0x2260, "equiv": 0x2261, "le": 0x2264,
        "ge": 0x2265, "sub": 0x2282, "sup": 0x2283, "nsub": 0x2284, "sube": 0x2286, "supe": 0x2287, "oplus": 0x2295,
        "otimes": 0x2297, "perp": 0x22A5, "sdot": 0x22C5, "lceil": 0x2308, "rceil": 0x2309, "lfloor": 0x230A,
        "rfloor": 0x230B, "lang": 0x27E8, "rang": 0x27E9, "loz": 0x25CA, "spades": 0x2660, "clubs": 0x2663,
        "hearts": 0x2665, "diams": 0x2666,
    ]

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
