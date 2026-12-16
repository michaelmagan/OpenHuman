import Foundation

enum HTMLQuote {
    // reply: quoted under the user's answer. Hidden content is removed, styles are dropped, and remote or cid:
    // pictures become their alt text (the reply carries no inline parts and loads nothing from the sender).
    // forward: the message as the user saw it. Pictures stay, styles are kept but scoped to the forwarded block,
    // and elements the styles hid get an inline display:none so they stay hidden where the styles are not applied.
    enum Mode: Sendable { case reply, forward }

    static let droppedWithContent: Set<String> = ["head", "iframe", "object", "embed", "noscript"]
    static let droppedTags: Set<String> = ["html", "body", "meta", "link", "base", "!doctype"]
    static let rawText: Set<String> = ["script", "style", "title"]

    static func clean(_ html: String, mode: Mode = .reply) -> String {
        let chars = Array(html.unicodeScalars)
        let sheet = QuoteStyleSheet(css: html.range(of: "<style", options: .caseInsensitive) == nil ? [] : styles(chars))
        var out = String.UnicodeScalarView()
        var scanner = TagScanner(chars: chars)
        var skipUntil: String?
        var hidden = HiddenRegion()
        while let token = scanner.next() {
            switch token {
            case .text(let range):
                if skipUntil == nil, !hidden.isActive { out.append(contentsOf: chars[range]) }
            case .raw:
                continue
            case .invalid:
                if skipUntil == nil, !hidden.isActive { out.append(contentsOf: "&lt;".unicodeScalars) }
            case let .tag(name, closing, selfClosing, rest):
                if let waiting = skipUntil {
                    if closing && name == waiting { skipUntil = nil }
                    continue
                }
                if hidden.isActive {
                    if closing ? hidden.close(name) : hidden.open(name, selfClosing: selfClosing) { continue }
                }
                if rawText.contains(name) || droppedTags.contains(name) { continue }
                if droppedWithContent.contains(name) {
                    if !closing && !selfClosing { skipUntil = name }
                    continue
                }
                if closing { out.append(contentsOf: "</\(name)>".unicodeScalars); continue }
                var attrs = parseAttributes(rest)
                let inlineHidden = HiddenMarkup.isHidden(attrs)
                let styleHidden = !inlineHidden && sheet.hides(name, attrs)
                if mode == .reply, inlineHidden || styleHidden {
                    if !selfClosing && !HiddenMarkup.voidElements.contains(name) { hidden.begin(name) }
                    continue
                }
                if styleHidden { hideInline(&attrs) }
                out.append(contentsOf: rewrite(name: name, attrs: attrs, mode: mode).unicodeScalars)
            }
        }
        let body = String(out)
        guard mode == .forward else { return body }
        let scope = "oh-fwd-" + hash(html)
        let css = sheet.scoped(to: "." + scope)
        guard !css.isEmpty else { return body }
        return "<div class=\"\(scope)\"><style>\(css)</style>" + body + "</div>"
    }

    // The text of every <style> that applies to the message: in the head or body, not inside a comment, a script,
    // a frame or a stylesheet for print only
    private static func styles(_ chars: [Unicode.Scalar]) -> [String] {
        var found: [String] = []
        var scanner = TagScanner(chars: chars)
        var skipUntil: String?
        while let token = scanner.next() {
            switch token {
            case let .raw(name, rest, content):
                guard name == "style", skipUntil == nil || skipUntil == "head" else { continue }
                let media = parseAttributes(rest).last { $0.name == "media" }?.value?.lowercased() ?? ""
                if media.isEmpty || media.contains("screen") || media.contains("all") { found.append(content) }
            case let .tag(name, closing, selfClosing, _):
                if let waiting = skipUntil {
                    if closing && name == waiting { skipUntil = nil }
                } else if !closing, !selfClosing, name != "head", droppedWithContent.contains(name) {
                    skipUntil = name
                }
            case .text, .invalid:
                continue
            }
        }
        return found
    }

    private static func hideInline(_ attrs: inout [(name: String, value: String?)]) {
        guard let index = attrs.lastIndex(where: { $0.name == "style" }) else {
            attrs.append((name: "style", value: "display:none"))
            return
        }
        let existing = (attrs[index].value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        attrs[index].value = existing.isEmpty || existing.hasSuffix(";") ? existing + "display:none" : existing + ";display:none"
    }

    private static func rewrite(name: String, attrs input: [(name: String, value: String?)], mode: Mode) -> String {
        var attrs = input
        attrs.removeAll { $0.name.hasPrefix("on") }
        attrs.removeAll { ["href", "src", "action", "formaction", "xlink:href"].contains($0.name) && isScript($0.value) }
        if mode == .reply {
            if name == "img", let src = attrs.last(where: { $0.name == "src" })?.value, isRemote(src) || isCID(src) {
                return altText(attrs)
            }
            if name == "img" || name == "input" || name == "video" || name == "audio" || name == "source" {
                attrs.removeAll { ["srcset", "src", "background", "poster"].contains($0.name) && isRemote($0.value) }
            }
            attrs.removeAll { $0.name == "background" && isRemote($0.value) }
            for index in attrs.indices where attrs[index].name == "style" {
                attrs[index].value = attrs[index].value.map(withoutRemoteURLs)
            }
        }
        var s = "<" + name
        for a in attrs {
            s += " " + a.name
            if let v = a.value { s += "=\"" + v.replacingOccurrences(of: "\"", with: "&quot;") + "\"" }
        }
        return s + ">"
    }

    private static func altText(_ attrs: [(name: String, value: String?)]) -> String {
        let alt = attrs.last { $0.name == "alt" }?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return alt.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // Drops the declarations of an inline style that would load something from a remote server
    private static func withoutRemoteURLs(_ style: String) -> String {
        guard style.range(of: "url(", options: .caseInsensitive) != nil else { return style }
        return HiddenMarkup.splitTopLevel(style, separator: ";").filter { !loadsRemote($0) }.joined(separator: ";")
    }

    private static func loadsRemote(_ declaration: String) -> Bool {
        let lower = declaration.lowercased()
        var search = lower.startIndex..<lower.endIndex
        while let open = lower.range(of: "url(", range: search) {
            let arg = lower[open.upperBound...].drop { $0.isWhitespace || $0 == "\"" || $0 == "'" }
            let plain = arg.hasPrefix("&quot;") ? arg.dropFirst(6) : arg
            if isRemote(String(plain.prefix { $0 != ")" })) { return true }
            search = open.upperBound..<lower.endIndex
        }
        return false
    }

    private static func isCID(_ v: String) -> Bool {
        v.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("cid:")
    }

    private static func isRemote(_ v: String?) -> Bool {
        guard let v = v?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return v.hasPrefix("http:") || v.hasPrefix("https:") || v.hasPrefix("//") || v.hasPrefix("ftp:")
            || v.contains(" http") || v.contains(",http")
    }

    private static func isScript(_ v: String?) -> Bool {
        guard let v else { return false }
        let compact = String(v.lowercased().unicodeScalars.filter { !$0.properties.isWhitespace && $0.value >= 0x20 })
        return compact.hasPrefix("javascript:") || compact.hasPrefix("vbscript:")
    }

    // FNV-1a, so the scope class of a given message is stable across runs
    private static func hash(_ s: String) -> String {
        var h: UInt32 = 0x811C_9DC5
        for byte in s.utf8 {
            h ^= UInt32(byte)
            h = h &* 0x0100_0193
        }
        return String(h, radix: 16)
    }

    static func parseAttributes(_ s: String) -> [(name: String, value: String?)] {
        var result: [(String, String?)] = []
        let c = Array(s.unicodeScalars)
        var i = 0
        func skipSpace() { while i < c.count, c[i].properties.isWhitespace || c[i] == "/" { i += 1 } }
        while i < c.count, result.count < 100 {
            skipSpace()
            var name = ""
            while i < c.count, !c[i].properties.isWhitespace, c[i] != "=", c[i] != "/" { name.unicodeScalars.append(c[i]); i += 1 }
            if name.isEmpty { i += 1; continue }
            skipSpace()
            var value: String?
            if i < c.count, c[i] == "=" {
                i += 1
                skipSpace()
                var v = String.UnicodeScalarView()
                if i < c.count, c[i] == "\"" || c[i] == "'" {
                    let q = c[i]
                    i += 1
                    while i < c.count, c[i] != q { v.append(c[i]); i += 1 }
                    i += 1
                } else {
                    while i < c.count, !c[i].properties.isWhitespace { v.append(c[i]); i += 1 }
                }
                value = String(v)
            }
            result.append((name.lowercased(), value))
        }
        return result
    }

    private struct TagScanner {
        enum Token {
            case text(Range<Int>)
            case tag(name: String, closing: Bool, selfClosing: Bool, rest: String)
            // script, style or title: everything up to the matching end tag, which is consumed with it
            case raw(name: String, rest: String, content: String)
            case invalid
        }

        let chars: [Unicode.Scalar]
        var i = 0

        init(chars: [Unicode.Scalar]) { self.chars = chars }

        mutating func next() -> Token? {
            while i < chars.count {
                if chars[i] != "<" {
                    let start = i
                    while i < chars.count, chars[i] != "<" { i += 1 }
                    return .text(start..<i)
                }
                if i + 3 < chars.count, chars[i + 1] == "!", chars[i + 2] == "-", chars[i + 3] == "-" {
                    var j = i + 4
                    while j + 2 < chars.count, !(chars[j] == "-" && chars[j + 1] == "-" && chars[j + 2] == ">") { j += 1 }
                    i = min(chars.count, j + 3)
                    continue
                }
                var j = i + 1
                var quote: Unicode.Scalar?
                while j < chars.count {
                    let d = chars[j]
                    if let q = quote { if d == q { quote = nil } } else if d == "\"" || d == "'" { quote = d } else if d == ">" { break }
                    j += 1
                }
                let tagText = String(String.UnicodeScalarView(chars[(i + 1)..<min(j, chars.count)]))
                i = min(chars.count, j + 1)
                let closing = tagText.hasPrefix("/")
                let body = closing ? String(tagText.dropFirst()) : tagText
                let name = String(body.prefix { !($0.isWhitespace || $0 == "/" || $0 == ">") }).lowercased()
                if name.isEmpty { return .invalid }
                let selfClosing = tagText.hasSuffix("/")
                let rest = String(body.dropFirst(name.count))
                if !closing, !selfClosing, HTMLQuote.rawText.contains(name) {
                    let start = i
                    let end = endTag(name, from: i)
                    let content = String(String.UnicodeScalarView(chars[start..<end]))
                    i = end
                    while i < chars.count, chars[i] != ">" { i += 1 }
                    i = min(chars.count, i + 1)
                    return .raw(name: name, rest: rest, content: content)
                }
                return .tag(name: name, closing: closing, selfClosing: selfClosing, rest: rest)
            }
            return nil
        }

        // Index of the "</name" that ends raw text, or the end of the input
        private func endTag(_ name: String, from start: Int) -> Int {
            let target = Array(name.unicodeScalars)
            var k = start
            while k + 1 + target.count < chars.count {
                if chars[k] == "<", chars[k + 1] == "/" {
                    var m = 0
                    while m < target.count, Self.lower(chars[k + 2 + m]) == target[m] { m += 1 }
                    if m == target.count {
                        let after = k + 2 + m
                        if after >= chars.count || chars[after] == ">" || chars[after] == "/" || chars[after].properties.isWhitespace {
                            return k
                        }
                    }
                }
                k += 1
            }
            return chars.count
        }

        private static func lower(_ c: Unicode.Scalar) -> Unicode.Scalar {
            (c.value >= 0x41 && c.value <= 0x5A) ? Unicode.Scalar(c.value + 0x20)! : c
        }
    }
}

// The parts of a message's stylesheets the quote needs: the rules that hide elements outside any @media block
// (by class, id or tag with class or id), and the whole sheet rewritten to apply only inside a forwarded block
struct QuoteStyleSheet {
    private struct Compound {
        var tag: String?
        var classes: [String] = []
        var ids: [String] = []
    }

    private struct HidingRule {
        let selector: Compound
        let hides: Bool
        let important: Bool
    }

    private enum Item {
        case statement
        case block(atName: String?, prelude: String, body: String)
    }

    private let sources: [String]
    private let rules: [HidingRule]

    init(css: [String]) {
        sources = css
        var rules: [HidingRule] = []
        for sheet in css {
            for case .block(nil, let prelude, let body) in Self.items(Self.stripComments(sheet)) {
                let decls = HiddenMarkup.declarations(body).filter { $0.property == "display" || $0.property == "visibility" }
                guard !decls.isEmpty else { continue }
                let hides = HiddenMarkup.hides(decls)
                let important = decls.contains { $0.important }
                for selector in HiddenMarkup.splitTopLevel(prelude, separator: ",") {
                    if rules.count < 500, let compound = Self.compound(selector) {
                        rules.append(HidingRule(selector: compound, hides: hides, important: important))
                    }
                }
            }
        }
        self.rules = rules
    }

    func hides(_ tag: String, _ attrs: [(name: String, value: String?)]) -> Bool {
        guard !rules.isEmpty else { return false }
        let classes = Set((attrs.last { $0.name == "class" }?.value ?? "").lowercased()
            .split(whereSeparator: { $0.isWhitespace }).map(String.init))
        let id = attrs.last { $0.name == "id" }?.value?.lowercased()
        var hidden = false
        var important = false
        for rule in rules {
            let s = rule.selector
            guard s.tag.map({ $0 == tag }) ?? true, s.classes.allSatisfy(classes.contains),
                  s.ids.allSatisfy({ $0 == id }) else { continue }
            if important && !rule.important { continue }
            hidden = rule.hides
            important = rule.important
        }
        guard hidden else { return false }
        if important { return true }
        // An inline display the sender set on the element wins over a stylesheet rule without !important
        let inline = (attrs.last { $0.name == "style" }?.value).map(HiddenMarkup.declarations) ?? []
        return !inline.contains { $0.property == "display" && $0.value != "none" }
    }

    func scoped(to scope: String) -> String {
        sources.map { Self.scope(Self.items(Self.stripComments($0)), to: scope) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static let keptAtRules: Set<String> = [
        "font-face", "keyframes", "-webkit-keyframes", "-moz-keyframes", "counter-style", "font-feature-values", "property",
    ]
    private static let nestedAtRules: Set<String> = ["media", "supports", "container", "layer"]

    private static func scope(_ items: [Item], to scope: String) -> String {
        var out: [String] = []
        for case let .block(atName, prelude, body) in items {
            if let atName {
                if nestedAtRules.contains(atName) {
                    let inner = Self.scope(Self.items(body), to: scope)
                    if !inner.isEmpty { out.append("@\(atName)\(prelude.dropFirst(atName.count + 1)){\(inner)}") }
                } else if keptAtRules.contains(atName) {
                    out.append(prelude + "{" + body + "}")
                }
                continue
            }
            let selectors = HiddenMarkup.splitTopLevel(prelude, separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                .map { scopeSelector($0, scope) }
            guard !selectors.isEmpty else { continue }
            out.append(selectors.joined(separator: ", ") + "{" + body + "}")
        }
        return out.joined(separator: "\n")
    }

    // `html`, `body` and `:root` stand for the forwarded block; every other selector is placed inside it
    static func scopeSelector(_ selector: String, _ scope: String) -> String {
        let rest = withoutDocumentPrefix(selector)
        return rest.isEmpty ? scope : scope + " " + rest
    }

    private static func withoutDocumentPrefix(_ selector: String) -> String {
        var s = Substring(selector.trimmingCharacters(in: .whitespacesAndNewlines))
        while true {
            let lower = s.lowercased()
            guard let root = ["html", "body", ":root"].first(where: { lower.hasPrefix($0) }) else { break }
            let after = s.dropFirst(root.count)
            guard after.isEmpty || after.first.map({ $0.isWhitespace || ".#[:>+~".contains($0) }) == true else { break }
            // Drop the whole compound (`body.x`, `html[lang]`) and the combinator after it
            var tail = after.drop { !($0.isWhitespace || $0 == ">" || $0 == "+" || $0 == "~") }
            tail = tail.drop { $0.isWhitespace }
            if tail.first == ">" { tail = tail.dropFirst().drop { $0.isWhitespace } }
            s = tail
        }
        return String(s)
    }

    // A single compound such as `.mobile`, `div.a.b` or `#promo`, after any `html`/`body` prefix
    private static func compound(_ selector: String) -> Compound? {
        let s = Array(withoutDocumentPrefix(selector).lowercased().unicodeScalars)
        guard !s.isEmpty else { return nil }
        func isIdent(_ c: Unicode.Scalar) -> Bool {
            (c.value >= 0x61 && c.value <= 0x7A) || (c.value >= 0x30 && c.value <= 0x39) || c == "-" || c == "_"
        }
        var result = Compound()
        var i = 0
        var tag = ""
        while i < s.count, isIdent(s[i]) { tag.unicodeScalars.append(s[i]); i += 1 }
        if !tag.isEmpty { result.tag = tag } else if i < s.count, s[i] == "*" { i += 1 }
        while i < s.count {
            let kind = s[i]
            guard kind == "." || kind == "#" else { return nil }
            i += 1
            var ident = ""
            while i < s.count, isIdent(s[i]) { ident.unicodeScalars.append(s[i]); i += 1 }
            guard !ident.isEmpty else { return nil }
            if kind == "." { result.classes.append(ident) } else { result.ids.append(ident) }
        }
        return result.classes.isEmpty && result.ids.isEmpty ? nil : result
    }

    // Removes /* comments */ and the <!-- --> markers some senders wrap a stylesheet in
    private static func stripComments(_ css: String) -> String {
        let c = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        var quote: Unicode.Scalar?
        while i < c.count {
            let ch = c[i]
            if let q = quote {
                out.append(ch)
                if ch == "\\", i + 1 < c.count { out.append(c[i + 1]); i += 2; continue }
                if ch == q { quote = nil }
                i += 1
                continue
            }
            if ch == "\"" || ch == "'" { quote = ch; out.append(ch); i += 1; continue }
            if ch == "/", i + 1 < c.count, c[i + 1] == "*" {
                var j = i + 2
                while j + 1 < c.count, !(c[j] == "*" && c[j + 1] == "/") { j += 1 }
                i = min(c.count, j + 2)
                out.append(" ")
                continue
            }
            if ch == "<", i + 3 < c.count, c[i + 1] == "!", c[i + 2] == "-", c[i + 3] == "-" { i += 4; continue }
            if ch == "-", i + 2 < c.count, c[i + 1] == "-", c[i + 2] == ">" { i += 3; continue }
            out.append(ch)
            i += 1
        }
        return String(out)
    }

    // Splits a stylesheet into statements (`@import ...;`) and blocks (`prelude { body }`), with nested braces kept
    // in the body
    private static func items(_ css: String) -> [Item] {
        let c = Array(css.unicodeScalars)
        var items: [Item] = []
        var i = 0
        while i < c.count {
            while i < c.count, c[i].properties.isWhitespace || c[i] == ";" || c[i] == "}" { i += 1 }
            guard i < c.count else { break }
            let start = i
            var depth = 0
            var quote: Unicode.Scalar?
            while i < c.count {
                let ch = c[i]
                if let q = quote {
                    if ch == "\\" { i += 1 } else if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == "(" || ch == "[" {
                    depth += 1
                } else if ch == ")" || ch == "]" {
                    depth = max(0, depth - 1)
                } else if depth == 0, ch == "{" || ch == ";" {
                    break
                }
                i += 1
            }
            let prelude = String(String.UnicodeScalarView(c[start..<min(i, c.count)])).trimmingCharacters(in: .whitespacesAndNewlines)
            guard i < c.count, c[i] == "{" else {
                items.append(.statement)
                i += 1
                continue
            }
            let bodyStart = i + 1
            var braces = 1
            quote = nil
            i += 1
            while i < c.count {
                let ch = c[i]
                if let q = quote {
                    if ch == "\\" { i += 1 } else if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == "{" {
                    braces += 1
                } else if ch == "}" {
                    braces -= 1
                    if braces == 0 { break }
                }
                i += 1
            }
            let body = String(String.UnicodeScalarView(c[bodyStart..<min(i, c.count)]))
            i += 1
            var atName: String?
            if prelude.hasPrefix("@") {
                atName = String(prelude.dropFirst().prefix { !$0.isWhitespace && $0 != "(" && $0 != "{" }).lowercased()
            }
            items.append(.block(atName: atName, prelude: prelude, body: body))
        }
        return items
    }
}
