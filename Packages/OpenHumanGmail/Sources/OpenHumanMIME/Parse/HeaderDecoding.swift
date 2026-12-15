import Foundation
import OpenHumanCore
import Synchronization

public enum HeaderDecoder {
    private static let hexNibble: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for b in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(b)] = b - UInt8(ascii: "0") }
        for b in UInt8(ascii: "A")...UInt8(ascii: "F") { table[Int(b)] = b - UInt8(ascii: "A") + 10 }
        for b in UInt8(ascii: "a")...UInt8(ascii: "f") { table[Int(b)] = b - UInt8(ascii: "a") + 10 }
        return table
    }()

    public static func decode(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        var out = ""
        out.reserveCapacity(value.utf8.count)
        var pendingWhitespace = ""
        var pendingLineBreak = false
        func takePendingWhitespace() -> String {
            // Why: unfolding drops the line break and keeps the space or tab after it; a bare break still separates words
            let taken = pendingWhitespace.isEmpty && pendingLineBreak ? " " : pendingWhitespace
            pendingWhitespace.removeAll(keepingCapacity: true)
            pendingLineBreak = false
            return taken
        }
        // Why: adjacent encoded words in one charset are decoded as one byte run, so a character some senders split
        // across two words (and UTF-8 under a Western label) still decodes whole
        var runCharset: String?
        var runNormalizedCharset: String?
        var runBytes = Data()
        func flush() {
            if let charset = runCharset {
                out += CharsetDecoder.decode(runBytes, declaredCharset: charset).text
            }
            runCharset = nil
            runNormalizedCharset = nil
            runBytes.removeAll(keepingCapacity: true)
        }
        var i = value.startIndex
        while i < value.endIndex {
            if value[i] == "=", let word = encodedWord(in: value, at: i) {
                let wordNormalized = CharsetDecoder.normalize(word.charset)
                if runCharset != nil {
                    if runNormalizedCharset == wordNormalized {
                        runBytes.append(word.bytes)
                    } else {
                        flush()
                        runCharset = word.charset
                        runNormalizedCharset = wordNormalized
                        runBytes.append(word.bytes)
                    }
                } else {
                    out += takePendingWhitespace()
                    runCharset = word.charset
                    runNormalizedCharset = wordNormalized
                    runBytes.append(word.bytes)
                }
                pendingWhitespace.removeAll(keepingCapacity: true)
                pendingLineBreak = false
                i = word.end
                continue
            }
            let c = value[i]
            if isLineBreak(c) {
                pendingLineBreak = true
            } else if c == " " || c == "\t" {
                pendingWhitespace.append(c)
            } else {
                flush()
                out += takePendingWhitespace()
                out.append(c)
            }
            i = value.index(after: i)
        }
        flush()
        return out + takePendingWhitespace()
    }

    // Why: Swift reads "\r\n" as one Character, so comparing against "\r" or "\n" alone misses a CRLF fold
    static func isLineBreak(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { $0 == "\r" || $0 == "\n" }
    }

    static func isFoldingWhitespace(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
    }

    private static func encodedWord(in s: String, at start: String.Index) -> (charset: String, bytes: Data, end: String.Index)? {
        let utf8 = s.utf8
        // examinedEnd is the last byte the ASCII scan looked at
        var examinedEnd = start
        let fast = asciiEncodedWord(in: s, at: start, examinedEnd: &examinedEnd)
        // Why: the byte scan only matches the Character-based scan while every byte it looked at, and the one after,
        // is ASCII; a combining mark can join "?", "=" or a space into another Character
        var checkEnd = examinedEnd
        for _ in 0..<2 where checkEnd < utf8.endIndex { checkEnd = utf8.index(after: checkEnd) }
        for b in utf8[start..<checkEnd] where b >= 0x80 {
            return characterEncodedWord(in: s, at: start)
        }
        return fast
    }

    private static func asciiEncodedWord(in s: String, at start: String.Index,
                                         examinedEnd: inout String.Index) -> (charset: String, bytes: Data, end: String.Index)? {
        let utf8 = s.utf8
        let qMark = UInt8(ascii: "?")
        let eq = UInt8(ascii: "=")
        let space = UInt8(ascii: " ")
        let open2 = utf8.index(after: start)
        examinedEnd = open2
        guard open2 < utf8.endIndex, utf8[open2] == qMark else { return nil }
        let afterOpen = utf8.index(after: open2)
        var q1 = afterOpen
        while q1 < utf8.endIndex, utf8[q1] != qMark { q1 = utf8.index(after: q1) }
        examinedEnd = q1
        guard q1 < utf8.endIndex, q1 > afterOpen else { return nil }
        let encStart = utf8.index(after: q1)
        examinedEnd = encStart
        guard encStart < utf8.endIndex else { return nil }
        let encByte = utf8[encStart]
        let q2 = utf8.index(after: encStart)
        examinedEnd = q2
        guard q2 < utf8.endIndex, utf8[q2] == qMark else { return nil }
        let isB = encByte == UInt8(ascii: "B") || encByte == UInt8(ascii: "b")
        let isQ = encByte == UInt8(ascii: "Q") || encByte == UInt8(ascii: "q")
        guard isB || isQ else { return nil }
        let textStart = utf8.index(after: q2)
        var cursor = textStart
        var closeStart: String.Index?
        while cursor < utf8.endIndex {
            let b = utf8[cursor]
            if b == space { examinedEnd = cursor; return nil }
            if b == qMark {
                let next = utf8.index(after: cursor)
                if next < utf8.endIndex, utf8[next] == eq {
                    closeStart = cursor
                    break
                }
            }
            cursor = utf8.index(after: cursor)
        }
        examinedEnd = cursor
        guard let close = closeStart else { return nil }
        let closeEnd = utf8.index(close, offsetBy: 2)
        examinedEnd = utf8.index(after: close)
        let textSlice = utf8[textStart..<close]
        let bytes: Data? = isB ? decodeBase64(textSlice) : decodeQ(textSlice)
        guard let bytes else { return nil }
        let charset = String(decoding: utf8[afterOpen..<q1], as: UTF8.self)
        return (charset, bytes, closeEnd)
    }

    // Why: Character-based reference scan, used when a non-ASCII byte could change where Characters begin and end
    private static func characterEncodedWord(in s: String, at start: String.Index) -> (charset: String, bytes: Data, end: String.Index)? {
        guard s[start...].hasPrefix("=?") else { return nil }
        let afterOpen = s.index(start, offsetBy: 2)
        guard let q1 = s[afterOpen...].firstIndex(of: "?") else { return nil }
        let charset = String(s[afterOpen..<q1])
        let encStart = s.index(after: q1)
        guard encStart < s.endIndex, let q2 = s[encStart...].firstIndex(of: "?"), s.distance(from: encStart, to: q2) == 1
        else { return nil }
        let encoding = s[encStart].uppercased()
        let textStart = s.index(after: q2)
        guard let close = s[textStart...].range(of: "?=") else { return nil }
        let text = s[textStart..<close.lowerBound]
        if charset.isEmpty || text.contains(" ") { return nil }
        let bytes: Data?
        switch encoding {
        case "B": bytes = decodeBase64(text.utf8)
        case "Q": bytes = decodeQ(text.utf8)
        default: return nil
        }
        guard let bytes else { return nil }
        return (charset, bytes, close.upperBound)
    }

    // Why: Foundation's decoder accepts surplus padding ("QQ===" decodes), so the word is padded to a multiple of
    // four and handed to it unchanged rather than reimplemented
    private static func decodeBase64(_ bytes: Substring.UTF8View) -> Data? {
        let rem = bytes.count % 4
        guard rem != 0 else { return Data(base64Encoded: Data(bytes)) }
        var padded = Data(capacity: bytes.count + 4 - rem)
        padded.append(contentsOf: bytes)
        padded.append(contentsOf: repeatElement(UInt8(ascii: "="), count: 4 - rem))
        return Data(base64Encoded: padded)
    }

    private static func decodeQ(_ bytes: Substring.UTF8View) -> Data? {
        var out = Data()
        out.reserveCapacity(bytes.count)
        var idx = bytes.startIndex
        let end = bytes.endIndex
        while idx < end {
            let b = bytes[idx]
            idx = bytes.index(after: idx)
            switch b {
            case UInt8(ascii: "_"):
                out.append(0x20)
            case UInt8(ascii: "="):
                guard idx < end else { return nil }
                let hi = bytes[idx]
                idx = bytes.index(after: idx)
                guard idx < end else { return nil }
                let lo = bytes[idx]
                idx = bytes.index(after: idx)
                let h = hexNibble[Int(hi)]
                let l = hexNibble[Int(lo)]
                if h != 0xFF, l != 0xFF {
                    out.append((h << 4) | l)
                } else {
                    // Why: integer parsing also takes a sign, so "=+F" decodes to 0x0F
                    guard let v = UInt8(String(decoding: [hi, lo], as: UTF8.self), radix: 16) else { return nil }
                    out.append(v)
                }
            default:
                out.append(b)
            }
        }
        return out
    }

    public static func messageIDs(_ value: String) -> [String] {
        var ids: [String] = []
        var current = ""
        var inside = false
        for c in value {
            switch c {
            case "<":
                inside = true
                current = "<"
            case ">" where inside:
                current.append(">")
                ids.append(current)
                current = ""
                inside = false
            case _ where c == "," || isFoldingWhitespace(c):
                if inside { continue }
                if !current.isEmpty { ids.append(current); current = "" }
            default:
                current.append(c)
            }
        }
        if !current.isEmpty, !inside { ids.append(current) }
        return ids.filter { $0.count > 2 }
    }
}

public enum AddressParser {
    public static func parseList(_ raw: String) -> (addresses: [EmailAddress], warnings: [String]) {
        var addresses: [EmailAddress] = []
        var warnings: [String] = []
        var pending = ""
        for item in splitTopLevel(raw) {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let candidate = pending.isEmpty ? trimmed : pending + ", " + trimmed
            if !candidate.contains("@") && !candidate.contains("<") && !candidate.contains(":") {
                pending = candidate
                continue
            }
            pending = ""
            if let colon = topLevelIndex(of: ":", in: candidate) {
                var members = String(candidate[candidate.index(after: colon)...])
                if members.hasSuffix(";") { members.removeLast() }
                let inner = parseList(members)
                addresses += inner.addresses
                warnings += inner.warnings
                continue
            }
            if let mailbox = parseMailbox(candidate) {
                addresses.append(mailbox)
            } else {
                warnings.append("address: unparseable entry skipped")
            }
        }
        if !pending.isEmpty { warnings.append("address: dangling text without an address") }
        return (addresses, warnings)
    }

    public static func parseMailbox(_ raw: String) -> EmailAddress? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = topLevelIndex(of: "<", in: text) {
            guard let close = text[open...].firstIndex(of: ">") else { return nil }
            let email = text[text.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            guard email.contains("@") else { return nil }
            let name = cleanName(String(text[..<open]))
            return EmailAddress(name: name, email: email)
        }
        let (bare, comment) = stripComments(text)
        let email = bare.trimmingCharacters(in: .whitespaces)
        guard email.contains("@"), !email.contains(" ") else { return nil }
        let name = comment.flatMap { cleanName($0) }
        return EmailAddress(name: name, email: email)
    }

    private static func cleanName(_ raw: String) -> String? {
        var (name, _) = stripComments(raw)
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 {
            name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        } else {
            name = name.replacingOccurrences(of: "\"", with: "")
        }
        name = HeaderDecoder.decode(name).split(whereSeparator: HeaderDecoder.isFoldingWhitespace)
            .joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    private static func stripComments(_ s: String) -> (String, String?) {
        var out = ""
        var comment = ""
        var firstComment: String?
        var depth = 0
        var inQuote = false
        var escaped = false
        for c in s {
            if escaped { if depth > 0 { comment.append(c) } else { out.append(c) }; escaped = false; continue }
            if c == "\\" { escaped = true; if depth == 0 { out.append(c) }; continue }
            if c == "\"" && depth == 0 { inQuote.toggle(); out.append(c); continue }
            if !inQuote && c == "(" { depth += 1; if depth == 1 { comment = "" } else { comment.append(c) }; continue }
            if !inQuote && c == ")" && depth > 0 {
                depth -= 1
                if depth == 0 { if firstComment == nil { firstComment = comment } } else { comment.append(c) }
                continue
            }
            if depth > 0 { comment.append(c) } else { out.append(c) }
        }
        return (out, firstComment)
    }

    static func splitTopLevel(_ s: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuote = false, escaped = false
        var paren = 0, angle = 0
        for c in s {
            if escaped { current.append(c); escaped = false; continue }
            switch c {
            case "\\": escaped = true; current.append(c)
            case "\"" where paren == 0: inQuote.toggle(); current.append(c)
            case "(" where !inQuote: paren += 1; current.append(c)
            case ")" where !inQuote && paren > 0: paren -= 1; current.append(c)
            case "<" where !inQuote && paren == 0: angle += 1; current.append(c)
            case ">" where !inQuote && paren == 0 && angle > 0: angle -= 1; current.append(c)
            case "," where !inQuote && paren == 0 && angle == 0:
                parts.append(current); current = ""
            case ";" where !inQuote && paren == 0 && angle == 0:
                current.append(c); parts.append(current); current = ""
            default: current.append(c)
            }
        }
        parts.append(current)
        var joined: [String] = []
        var group: String?
        for p in parts {
            if var g = group {
                g += "," + p
                if p.trimmingCharacters(in: .whitespaces).hasSuffix(";") { joined.append(g); group = nil } else { group = g }
            } else if topLevelIndex(of: ":", in: p) != nil, !p.trimmingCharacters(in: .whitespaces).hasSuffix(";") {
                group = p
            } else {
                joined.append(p)
            }
        }
        if let group { joined.append(group) }
        return joined
    }

    private static func topLevelIndex(of ch: Character, in s: String) -> String.Index? {
        var inQuote = false, escaped = false
        var paren = 0, angle = 0
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            defer { i = s.index(after: i) }
            if escaped { escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "\"" && paren == 0 { inQuote.toggle(); continue }
            if inQuote { continue }
            if c == "(" { paren += 1; continue }
            if c == ")" && paren > 0 { paren -= 1; continue }
            if paren > 0 { continue }
            if c == ch && angle == 0 { return i }
            if c == "<" { angle += 1 } else if c == ">" && angle > 0 { angle -= 1 }
        }
        return nil
    }
}

public enum MIMEDate {
    private static let fallbackFormats = [
        "d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm Z", "d MMM yy HH:mm:ss Z", "d MMM yy HH:mm Z",
        "d MMM yyyy HH:mm:ss zzz", "d MMM yyyy HH:mm zzz", "d MMM yy HH:mm:ss zzz",
        "d MMM yyyy HH:mm:ss",
    ]

    private struct FallbackState {
        let formatters: [DateFormatter]
        let gmtCalendar: Calendar

        init() {
            let locale = Locale(identifier: "en_US_POSIX")
            let gmt = TimeZone(identifier: "GMT")!
            self.formatters = MIMEDate.fallbackFormats.map { format in
                let f = DateFormatter()
                f.locale = locale
                f.timeZone = gmt
                f.dateFormat = format
                return f
            }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = gmt
            self.gmtCalendar = cal
        }
    }

    private static let fallback = Mutex(FallbackState())

    public static func parse(_ raw: String) -> Date? {
        var s = stripComments(raw)
        s = collapseFoldingWhitespace(s)
        if let comma = s.firstIndex(of: ","), s.distance(from: s.startIndex, to: comma) <= 9 {
            s = String(s[s.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
        }
        guard !s.isEmpty else { return nil }
        // Why: the fast path only answers for shapes it decodes exactly as the formatters do; anything else,
        // including every date it would reject, goes to the formatters so the result never differs
        return parseFast(s) ?? parseWithFallback(s)
    }

    private static func stripComments(_ raw: String) -> String {
        guard raw.contains("(") else { return raw }
        var out = ""
        out.reserveCapacity(raw.utf8.count)
        var idx = raw.startIndex
        let end = raw.endIndex
        while idx < end {
            if raw[idx] == "(" {
                if let close = raw[idx...].firstIndex(of: ")") {
                    idx = raw.index(after: close)
                    continue
                }
            }
            out.append(raw[idx])
            idx = raw.index(after: idx)
        }
        return out
    }

    private static func collapseFoldingWhitespace(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        var inSpace = true
        for c in s {
            if HeaderDecoder.isFoldingWhitespace(c) {
                if !inSpace {
                    out.append(" ")
                    inSpace = true
                }
            } else {
                out.append(c)
                inSpace = false
            }
        }
        if out.last == " " { out.removeLast() }
        return out
    }

    private static func parseFast(_ s: String) -> Date? {
        var mutable = s
        return mutable.withUTF8 { bytes -> Date? in
            let count = bytes.count
            // Collect up to 6 space-separated token ranges
            var starts = (0, 0, 0, 0, 0, 0)
            var ends = (0, 0, 0, 0, 0, 0)
            var tokenCount = 0
            var i = 0
            while i < count {
                while i < count, bytes[i] == 0x20 { i += 1 }
                if i >= count { break }
                let start = i
                while i < count, bytes[i] != 0x20 { i += 1 }
                switch tokenCount {
                case 0: starts.0 = start; ends.0 = i
                case 1: starts.1 = start; ends.1 = i
                case 2: starts.2 = start; ends.2 = i
                case 3: starts.3 = start; ends.3 = i
                case 4: starts.4 = start; ends.4 = i
                default: return nil
                }
                tokenCount += 1
            }
            guard tokenCount == 4 || tokenCount == 5 else { return nil }

            func parseUInt(_ start: Int, _ end: Int, minDigits: Int, maxDigits: Int) -> Int? {
                let len = end - start
                guard len >= minDigits, len <= maxDigits else { return nil }
                var val = 0
                var k = start
                while k < end {
                    let b = bytes[k]
                    guard b >= 0x30 && b <= 0x39 else { return nil }
                    val = val * 10 + Int(b - 0x30)
                    k += 1
                }
                return val
            }

            guard let day = parseUInt(starts.0, ends.0, minDigits: 1, maxDigits: 2),
                  let month = parseMonth(bytes, starts.1, ends.1),
                  let year = parseUInt(starts.2, ends.2, minDigits: 4, maxDigits: 4) else {
                return nil
            }
            // Why: two-digit years and years before the 1582 Gregorian reform follow the formatter's calendar rules
            guard year >= 1600, day >= 1, day <= daysInMonth(year: year, month: month) else { return nil }

            // Parse HH:mm or HH:mm:ss
            let tStart = starts.3
            let tEnd = ends.3
            var c1 = -1
            var c2 = -1
            var k = tStart
            while k < tEnd {
                if bytes[k] == UInt8(ascii: ":") {
                    if c1 == -1 { c1 = k } else if c2 == -1 { c2 = k } else { return nil }
                }
                k += 1
            }
            guard c1 > tStart else { return nil }
            let hasSeconds = c2 != -1
            guard let hour = parseUInt(tStart, c1, minDigits: 1, maxDigits: 2),
                  let minute = parseUInt(c1 + 1, hasSeconds ? c2 : tEnd, minDigits: 1, maxDigits: 2),
                  hour <= 23, minute <= 59 else {
                return nil
            }
            let second: Int
            if hasSeconds {
                guard let sec = parseUInt(c2 + 1, tEnd, minDigits: 1, maxDigits: 2), sec <= 59 else {
                    return nil
                }
                second = sec
            } else {
                second = 0
            }

            let offsetSeconds: Int
            if tokenCount == 4 {
                guard hasSeconds else { return nil }
                offsetSeconds = 0
            } else {
                let tzStart = starts.4
                let tzEnd = ends.4
                let tzLen = tzEnd - tzStart
                if tzLen == 5, (bytes[tzStart] == UInt8(ascii: "+") || bytes[tzStart] == UInt8(ascii: "-")),
                   let tzH = parseUInt(tzStart + 1, tzStart + 3, minDigits: 2, maxDigits: 2),
                   let tzM = parseUInt(tzStart + 3, tzStart + 5, minDigits: 2, maxDigits: 2),
                   tzH <= 23, tzM <= 59 {
                    let sign = bytes[tzStart] == UInt8(ascii: "-") ? -1 : 1
                    offsetSeconds = sign * (tzH * 3600 + tzM * 60)
                } else if let known = parseTimezoneAbbrev(bytes, tzStart, tzEnd),
                          known.isUniversal || (1970...2100).contains(year) {
                    // Why: the formatters read US zone names through the region's history (local mean time before
                    // 1883, Chicago's 1936 change), so fixed offsets are only used for years checked against them
                    offsetSeconds = known.offset
                } else {
                    return nil
                }
            }

            let days = daysFromCivil(year: year, month: month, day: day)
            let epoch = days * 86_400 + Int64(hour * 3600 + minute * 60 + second - offsetSeconds)
            return Date(timeIntervalSince1970: TimeInterval(epoch))
        }
    }

    private static func parseMonth(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Int? {
        guard end - start == 3 else { return nil }
        let c0 = b[start] | 0x20
        let c1 = b[start + 1] | 0x20
        let c2 = b[start + 2] | 0x20
        switch (c0, c1, c2) {
        case (0x6A, 0x61, 0x6E): return 1  // jan
        case (0x66, 0x65, 0x62): return 2  // feb
        case (0x6D, 0x61, 0x72): return 3  // mar
        case (0x61, 0x70, 0x72): return 4  // apr
        case (0x6D, 0x61, 0x79): return 5  // may
        case (0x6A, 0x75, 0x6E): return 6  // jun
        case (0x6A, 0x75, 0x6C): return 7  // jul
        case (0x61, 0x75, 0x67): return 8  // aug
        case (0x73, 0x65, 0x70): return 9  // sep
        case (0x6F, 0x63, 0x74): return 10 // oct
        case (0x6E, 0x6F, 0x76): return 11 // nov
        case (0x64, 0x65, 0x63): return 12 // dec
        default: return nil
        }
    }

    private static func parseTimezoneAbbrev(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> (offset: Int, isUniversal: Bool)? {
        let len = end - start
        if len == 1, (b[start] | 0x20) == 0x7A { return (0, true) } // Z
        if len == 2, (b[start] | 0x20) == 0x75, (b[start + 1] | 0x20) == 0x74 { return (0, true) } // UT
        guard len == 3 else { return nil }
        let c0 = b[start] | 0x20
        let c1 = b[start + 1] | 0x20
        let c2 = b[start + 2] | 0x20
        switch (c0, c1, c2) {
        case (0x67, 0x6D, 0x74), (0x75, 0x74, 0x63): return (0, true)   // gmt, utc
        case (0x65, 0x73, 0x74): return (-5 * 3600, false)              // est
        case (0x65, 0x64, 0x74): return (-4 * 3600, false)              // edt
        case (0x63, 0x73, 0x74): return (-6 * 3600, false)              // cst
        case (0x63, 0x64, 0x74): return (-5 * 3600, false)              // cdt
        case (0x6D, 0x73, 0x74): return (-7 * 3600, false)              // mst
        case (0x6D, 0x64, 0x74): return (-6 * 3600, false)              // mdt
        case (0x70, 0x73, 0x74): return (-8 * 3600, false)              // pst
        case (0x70, 0x64, 0x74): return (-7 * 3600, false)              // pdt
        default: return nil
        }
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        default: return 0
        }
    }

    // Howard Hinnant's civil-from-days inverse: days since 1970-01-01 in proleptic Gregorian calendar.
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year - (month <= 2 ? 1 : 0))
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func parseWithFallback(_ s: String) -> Date? {
        fallback.withLock { state in
            for formatter in state.formatters {
                guard let date = formatter.date(from: s) else { continue }
                let year = state.gmtCalendar.component(.year, from: date)
                if year < 100 {
                    return state.gmtCalendar.date(byAdding: .year, value: year < 50 ? 2000 : 1900, to: date)
                }
                return date
            }
            return nil
        }
    }
}
