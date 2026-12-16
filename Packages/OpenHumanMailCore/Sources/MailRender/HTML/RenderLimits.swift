import Foundation

public struct RenderLimits: Sendable, Hashable {
    public var maxInputBytes: Int
    public var maxNestingDepth: Int
    public var maxTableDepth: Int
    public var maxElements: Int
    public var maxAttributeLength: Int
    public var maxStyleAttributeLength: Int
    public var maxDataURLLength: Int
    public var maxStylesheetBytes: Int
    public var maxClasses: Int

    public init(maxInputBytes: Int = 4 << 20, maxNestingDepth: Int = 200, maxTableDepth: Int = 24,
                maxElements: Int = 100_000, maxAttributeLength: Int = 16 << 10, maxStyleAttributeLength: Int = 32 << 10,
                maxDataURLLength: Int = 2 << 20, maxStylesheetBytes: Int = 512 << 10, maxClasses: Int = 32) {
        self.maxInputBytes = maxInputBytes
        self.maxNestingDepth = maxNestingDepth
        self.maxTableDepth = maxTableDepth
        self.maxElements = maxElements
        self.maxAttributeLength = maxAttributeLength
        self.maxStyleAttributeLength = maxStyleAttributeLength
        self.maxDataURLLength = maxDataURLLength
        self.maxStylesheetBytes = maxStylesheetBytes
        self.maxClasses = maxClasses
    }

    public static let `default` = RenderLimits()
}

enum NestingLimiter {
    struct Kind: OptionSet {
        let rawValue: UInt8
        static let void = Kind(rawValue: 1)
        static let optionalEnd = Kind(rawValue: 2)
        static let rawText = Kind(rawValue: 4)
        static let formatting = Kind(rawValue: 8)
        static let special = Kind(rawValue: 16)
        static let scope = Kind(rawValue: 32)
        static let listTransparent = Kind(rawValue: 64)
    }

    // Why: one lookup per tag gives every category the parser model needs
    private static let kinds: [String: Kind] = {
        var kinds: [String: Kind] = [:]
        func add(_ kind: Kind, _ names: [String]) { for name in names { kinds[name, default: []].insert(kind) } }
        add(.void, ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
                    "track", "wbr", "keygen", "basefont", "bgsound", "frame", "image", "isindex"])
        add(.optionalEnd, ["p", "li", "dt", "dd", "option", "optgroup", "rb", "rt", "rp", "rtc", "tr", "td", "th",
                           "tbody", "thead", "tfoot", "colgroup", "caption", "html", "head", "body"])
        add(.rawText, ["script", "style", "xmp", "iframe", "noembed", "noframes", "textarea", "title"])
        add(.formatting, ["a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt",
                          "u"])
        add(.special, ["address", "applet", "area", "article", "aside", "base", "basefont", "bgsound", "blockquote",
                       "body", "br", "button", "caption", "center", "col", "colgroup", "dd", "details", "dir", "div",
                       "dl", "dt", "embed", "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset",
                       "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hgroup", "hr", "html", "iframe", "img",
                       "input", "keygen", "li", "link", "listing", "main", "marquee", "menu", "meta", "nav", "noembed",
                       "noframes", "noscript", "object", "ol", "p", "param", "plaintext", "pre", "script", "search",
                       "section", "select", "source", "style", "summary", "table", "tbody", "td", "template",
                       "textarea", "tfoot", "th", "thead", "title", "tr", "track", "ul", "wbr", "xmp"])
        add(.scope, ["applet", "caption", "marquee", "object", "table", "td", "template", "th"])
        add(.listTransparent, ["address", "div", "p", "li"])
        return kinds
    }()

    // Why: models the parser's open elements so implied closes free depth; when unsure it keeps counting, never less
    struct OpenElements {
        struct Entry {
            let name: String
            let key: String?
            let counted: Bool
            let marker: Bool
        }

        private(set) var depth = 0
        private(set) var tableDepth = 0
        private var entries: [Entry] = []
        private var positions: [String: [Int]] = [:]
        private var special: [Int] = []
        private var scope: [Int] = []
        private var listStop: [Int] = []
        private var markers: [Int] = []
        // Why: formatting elements closed by a block end tag stay in the parser's reopen list until their cell closes
        private var reopenable: [[String]] = [[]]

        private func last(_ name: String) -> Int { positions[name]?.last ?? -1 }
        private var lastScope: Int { scope.last ?? -1 }

        mutating func push(_ name: String, kind: Kind, key: String?, counted: Bool) {
            let index = entries.count
            let marker = name == "td" || name == "th" || name == "caption"
            entries.append(Entry(name: name, key: key, counted: counted, marker: marker))
            positions[name, default: []].append(index)
            if kind.contains(.special) {
                special.append(index)
                if !kind.contains(.listTransparent) { listStop.append(index) }
            }
            if kind.contains(.scope) { scope.append(index) }
            if marker {
                markers.append(index)
                reopenable.append([])
            }
            if counted {
                depth += 1
                if name == "table" { tableDepth += 1 }
            }
        }

        mutating func pop(to target: Int) {
            guard target >= 0, target < entries.count else { return }
            var lowestMarker = Int.max
            for m in markers.reversed() {
                guard m >= target else { break }
                lowestMarker = m
            }
            var reopened: [String] = []
            while entries.count > target {
                let index = entries.count - 1
                let entry = entries.removeLast()
                positions[entry.name]?.removeLast()
                if special.last == index { special.removeLast() }
                if listStop.last == index { listStop.removeLast() }
                if scope.last == index { scope.removeLast() }
                if entry.marker {
                    markers.removeLast()
                    depth -= reopenable.removeLast().count
                }
                if entry.counted {
                    depth -= 1
                    if entry.name == "table" { tableDepth -= 1 }
                }
                if let key = entry.key, index > target, index < lowestMarker { reopened.append(key) }
            }
            for key in reopened.reversed() { keepReopenable(key) }
        }

        // Why: the parser keeps at most three identical formatting elements to reopen, so a repeated one is capped
        private mutating func keepReopenable(_ key: String) {
            let top = reopenable.count - 1
            var same = 0
            for k in reopenable[top] where k == key { same += 1 }
            if same >= 3, let first = reopenable[top].firstIndex(of: key) {
                reopenable[top].remove(at: first)
            } else {
                depth += 1
            }
            reopenable[top].append(key)
        }

        mutating func openOptional(_ name: String, kind: Kind) {
            switch name {
            case "td", "th":
                let table = last("table")
                guard table >= 0 else { return }
                let cell = max(last("td"), last("th"))
                if cell > table { pop(to: cell) }
            case "tr":
                let table = last("table")
                guard table >= 0 else { return }
                if let open = [last("tr"), last("td"), last("th")].filter({ $0 > table }).min() { pop(to: open) }
            case "caption":
                let table = last("table")
                guard table >= 0 else { return }
                if table + 1 < entries.count { pop(to: table + 1) }
            case "li":
                let item = last("li")
                if item > (listStop.last ?? -1) { pop(to: item) }
            case "p":
                let paragraph = last("p")
                if paragraph > max(lastScope, last("button")) { pop(to: paragraph) }
            default:
                return
            }
            push(name, kind: kind, key: nil, counted: false)
        }

        mutating func close(_ name: String, kind: Kind) {
            let index = last(name)
            guard index >= 0 else { return }
            switch name {
            case "td", "th", "tr", "caption":
                if index > last("table") { pop(to: index) }
            case "table":
                pop(to: index)
            case "li":
                if index > max(lastScope, last("ul"), last("ol")) { pop(to: index) }
            case "p":
                if index > max(lastScope, last("button")) { pop(to: index) }
            case "form":
                return
            default:
                if kind.contains(.formatting) {
                    // Why: with a block opened inside, the parser moves the block and keeps the depth
                    if index > lastScope, (special.last ?? -1) < index { pop(to: index) }
                } else if kind.contains(.scope) {
                    if index == lastScope { pop(to: index) }
                } else if kind.contains(.special) {
                    if index > lastScope { pop(to: index) }
                } else if (special.last ?? -1) < index {
                    pop(to: index)
                }
            }
        }
    }

    private static func withUTF8Bytes<R>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let result = string.utf8.withContiguousStorageIfAvailable(body) {
            return result
        }
        var copy = string
        return copy.withUTF8(body)
    }

    static func limit(_ html: String, maxDepth: Int, maxTableDepth: Int) -> (html: String, changed: Bool) {
        withUTF8Bytes(html) { bytes in
            let n = bytes.count
            var removals: [Range<Int>] = []
            var open = OpenElements()
            var suppressed: [String: Int] = [:]
            var i = 0
            @inline(__always) func lower(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? b + 32 : b }
            @inline(__always) func isAlpha(_ b: UInt8) -> Bool { (b >= 65 && b <= 90) || (b >= 97 && b <= 122) }
            @inline(__always) func isSpace(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 10 || b == 12 || b == 13 }

            func skipTagRest(_ j: inout Int) -> Bool {
                var quote: UInt8 = 0
                while j < n {
                    let b = bytes[j]
                    if quote != 0 {
                        if b == quote { quote = 0 }
                    } else if b == 34 || b == 39 {
                        var k = j - 1
                        while k >= 0, isSpace(bytes[k]) { k -= 1 }
                        if k >= 0, bytes[k] == 61 { quote = b }
                    } else if b == 62 {
                        j += 1
                        return true
                    }
                    j += 1
                }
                return false
            }

            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 32) { nameBuf in
                while i < n {
                    guard bytes[i] == 60 else { i += 1; continue }
                    let start = i
                    if i + 3 < n, bytes[i + 1] == 33, bytes[i + 2] == 45, bytes[i + 3] == 45 {
                        var j = i + 4
                        if j < n, bytes[j] == 62 { i = j + 1; continue }
                        if j + 1 < n, bytes[j] == 45, bytes[j + 1] == 62 { i = j + 2; continue }
                        while j + 2 < n, !(bytes[j] == 45 && bytes[j + 1] == 45 && bytes[j + 2] == 62) { j += 1 }
                        i = min(n, j + 3)
                        continue
                    }
                    if i + 1 < n, bytes[i + 1] == 33 || bytes[i + 1] == 63 {
                        var j = i + 2
                        while j < n, bytes[j] != 62 { j += 1 }
                        i = min(n, j + 1)
                        continue
                    }
                    let isEnd = i + 1 < n && bytes[i + 1] == 47
                    var j = i + (isEnd ? 2 : 1)
                    guard j < n, isAlpha(bytes[j]) else { i += 1; continue }
                    var nameLen = 0
                    while j < n, !isSpace(bytes[j]), bytes[j] != 47, bytes[j] != 62 {
                        if nameLen < 32 {
                            nameBuf[nameLen] = lower(bytes[j])
                            nameLen += 1
                        }
                        j += 1
                    }
                    guard skipTagRest(&j) else { break }
                    let name = String(decoding: nameBuf[..<nameLen], as: UTF8.self)
                    let kind = kinds[name] ?? []
                    let range = start..<j
                    if isEnd {
                        if let s = suppressed[name], s > 0 {
                            suppressed[name] = s - 1
                            removals.append(range)
                        } else {
                            open.close(name, kind: kind)
                        }
                        i = j
                        continue
                    }
                    if kind.contains(.rawText) {
                        var k = j
                        let needleLen = 2 + nameLen
                        search: while k + needleLen <= n {
                            if bytes[k] == 60, bytes[k + 1] == 47 {
                                var match = true
                                for offset in 0..<nameLen where lower(bytes[k + 2 + offset]) != nameBuf[offset] {
                                    match = false
                                    break
                                }
                                if match { break search }
                            }
                            k += 1
                        }
                        i = k
                        continue
                    }
                    if name == "plaintext" { break }
                    if kind.contains(.void) { i = j; continue }
                    if kind.contains(.optionalEnd) {
                        open.openOptional(name, kind: kind)
                        i = j
                        continue
                    }
                    // Why: a new link closes the open one, so links get headroom past the limit and survive a tag flood
                    let isLink = name == "a"
                    if isLink || name == "nobr" { open.close(name, kind: kind) }
                    let overTable = name == "table" && open.tableDepth >= maxTableDepth
                    let overLimit = isLink ? open.depth / 2 >= maxDepth : open.depth >= maxDepth
                    if overLimit || overTable {
                        suppressed[name, default: 0] += 1
                        removals.append(range)
                    } else {
                        let key = kind.contains(.formatting) ? String(decoding: bytes[range], as: UTF8.self) : nil
                        open.push(name, kind: kind, key: key, counted: true)
                    }
                    i = j
                }
            }
            guard !removals.isEmpty else { return (html, false) }
            let removedCount = removals.reduce(0) { $0 + $1.count }
            let outCount = n - removedCount
            let out = String(unsafeUninitializedCapacity: outCount) { dest in
                guard let src = bytes.baseAddress, let dst = dest.baseAddress else { return 0 }
                var written = 0
                var cursor = 0
                for r in removals {
                    let len = r.lowerBound - cursor
                    if len > 0 {
                        dst.advanced(by: written).initialize(from: src.advanced(by: cursor), count: len)
                        written += len
                    }
                    cursor = r.upperBound
                }
                let tail = n - cursor
                if tail > 0 {
                    dst.advanced(by: written).initialize(from: src.advanced(by: cursor), count: tail)
                    written += tail
                }
                return written
            }
            return (out, true)
        }
    }

    static func truncated(_ html: String, maxBytes: Int) -> (html: String, truncated: Bool) {
        guard html.utf8.count > maxBytes else { return (html, false) }
        let limit = max(0, maxBytes)
        guard limit > 0 else { return ("", true) }
        return withUTF8Bytes(html) { bytes in
            var end = min(limit, bytes.count)
            var k = end - 1, continuation = 0
            while k >= 0, bytes[k] & 0xC0 == 0x80, continuation < 3 { k -= 1; continuation += 1 }
            if k >= 0 {
                let lead = bytes[k]
                let needed = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
                if continuation + 1 < needed { end = k }
            }
            guard end > 0 else { return ("", true) }
            let out = String(unsafeUninitializedCapacity: end) { dest in
                guard let src = bytes.baseAddress, let dst = dest.baseAddress else { return 0 }
                dst.initialize(from: src, count: end)
                return end
            }
            return (out, true)
        }
    }
}

func hasNonWhitespaceContent(_ text: String) -> Bool {
    for scalar in text.unicodeScalars {
        if scalar.value > 0x20 && scalar.value < 0x7F { return true }
        if !CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
    }
    return false
}
