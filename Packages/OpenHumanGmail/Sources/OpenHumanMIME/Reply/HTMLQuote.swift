import Foundation

enum HTMLQuote {
    // reply: quoted under the user's answer. Hidden content is removed, styles are dropped, and remote or cid:
    // pictures become their alt text (the reply carries no inline parts and loads nothing from the sender).
    // forward: the message as the user saw it. Web and cid: pictures stay (a picture on the sender's machine or network,
    // such as file: or smb:, becomes its alt text in both modes), styles are kept but scoped to the forwarded block,
    // and elements the styles hid get an inline display:none so they stay hidden where the styles are not applied.
    // Both modes drop active content: scripts, frames, forms, SVG and MathML, event handlers, links and sources with a
    // scheme that runs code or carries a document (javascript, vbscript, livescript, data, blob, about), and CSS that
    // runs code or loads such a URL.
    enum Mode: Sendable { case reply, forward }

    static let droppedWithContent: Set<String> = [
        "head", "iframe", "object", "embed", "noscript", "applet", "frameset", "svg", "math", "select", "template", "portal",
    ]
    static let droppedTags: Set<String> = [
        "html", "body", "meta", "link", "base", "!doctype", "form", "input", "button", "textarea", "frame", "keygen",
    ]
    static let rawText: Set<String> = ["script", "style", "title"]

    // Attributes whose value is a URL the browser loads or follows
    static let urlAttributes: Set<String> = [
        "href", "src", "action", "background", "poster", "cite", "longdesc", "lowsrc", "dynsrc", "data", "codebase",
    ]
    // URL attributes that load a picture. A cid: link (`<a href>`) loads nothing, so it is left alone
    static let pictureAttributes: Set<String> = ["src", "background", "poster", "lowsrc", "dynsrc"]
    // Attributes that only matter for active content; dropped whatever their value
    static let activeAttributes: Set<String> = ["formaction", "xlink:href", "srcdoc"]

    // The scope class wraps forwarded styles. Why: the reader reserves `oh-` names and drops every rule that uses one,
    // so a forward read in OpenHuman would lose all its styles under an `oh-` class
    static let scopePrefix = "fwd-"

    // inlineContentIDs: the Content-IDs whose parts travel with a forward. When given, a forward turns a cid: picture
    // without a part into its alt text, as a reply does for every cid: picture. nil keeps every cid: reference.
    static func clean(_ html: String, mode: Mode = .reply, inlineContentIDs: Set<String>? = nil) -> String {
        let chars = Array(html.unicodeScalars)
        let known: Set<String>? = mode == .reply ? [] : inlineContentIDs.map { Set($0.map(QuoteURL.contentID)) }
        let carried: (String) -> Bool = { id in known.map { $0.contains(QuoteURL.contentID(id)) } ?? true }
        let sheet = QuoteStyleSheet(css: html.range(of: "<style", options: .caseInsensitive) == nil ? [] : styles(chars))
        var out = String.UnicodeScalarView()
        var scanner = TagScanner(chars: chars)
        var skip: (name: String, depth: Int)?
        var hidden = HiddenRegion()
        while let token = scanner.next() {
            switch token {
            case .text(let range):
                if skip == nil, !hidden.isActive { out.append(contentsOf: chars[range]) }
            case .raw:
                continue
            case .invalid:
                if skip == nil, !hidden.isActive { out.append(contentsOf: "&lt;".unicodeScalars) }
            case let .tag(name, closing, selfClosing, rest):
                if let waiting = skip {
                    if name == waiting.name, !selfClosing {
                        let depth = waiting.depth + (closing ? -1 : 1)
                        skip = depth == 0 ? nil : (name: waiting.name, depth: depth)
                    }
                    continue
                }
                if hidden.isActive {
                    if closing ? hidden.close(name) : hidden.open(name, selfClosing: selfClosing) { continue }
                }
                if rawText.contains(name) || droppedTags.contains(name) { continue }
                if droppedWithContent.contains(name) {
                    // Why: a void element such as <embed> has no end tag, so waiting for one would drop the rest
                    if !closing && !selfClosing && !HiddenMarkup.voidElements.contains(name) { skip = (name: name, depth: 1) }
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
                out.append(contentsOf: rewrite(name: name, attrs: attrs, mode: mode, carried: carried).unicodeScalars)
            }
        }
        let body = String(out)
        guard mode == .forward else { return body }
        let scope = scopePrefix + hash(html)
        let css = sheet.scoped(to: "." + scope, carried: carried)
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
                } else if !closing, !selfClosing, name != "head", droppedWithContent.contains(name),
                          !HiddenMarkup.voidElements.contains(name) {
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

    private static func rewrite(name: String, attrs input: [(name: String, value: String?)], mode: Mode,
                                carried: (String) -> Bool) -> String {
        var attrs = input
        attrs.removeAll { $0.name.hasPrefix("on") || activeAttributes.contains($0.name) }
        let pictureData = name == "img" || name == "source" || name == "video" || name == "audio"
        attrs.removeAll { attr in
            guard let value = attr.value else { return false }
            if pictureAttributes.contains(attr.name), QuoteURL.isLocalSource(value) { return true }
            if urlAttributes.contains(attr.name) { return !QuoteURL.isSafe(value, imageData: pictureData && attr.name == "src") }
            if attr.name == "srcset" { return !QuoteURL.isSafeSourceSet(value) || QuoteURL.hasLocalSource(sourceSet: value) }
            return false
        }
        // A picture whose source was removed would show as an empty broken-image box
        if name == "img", input.contains(where: { $0.name == "src" && $0.value != nil }),
           !attrs.contains(where: { $0.name == "src" && $0.value != nil }) {
            return altText(attrs)
        }
        // A cid: picture whose part does not travel with the message would show as a broken image
        if name == "img", let src = attrs.last(where: { $0.name == "src" })?.value, let id = QuoteURL.cid(src), !carried(id) {
            return altText(attrs)
        }
        attrs.removeAll { attr in
            guard pictureAttributes.contains(attr.name), let value = attr.value, let id = QuoteURL.cid(value) else {
                return false
            }
            return !carried(id)
        }
        for index in attrs.indices where attrs[index].name == "style" {
            attrs[index].value = attrs[index].value.map { QuoteCSS.safeDeclarations($0, carried: carried) }
        }
        if mode == .reply {
            if name == "img", let src = attrs.last(where: { $0.name == "src" })?.value, isRemote(src) {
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

    // A picture source the recipient's client would fetch from somewhere: any scheme but cid: and data: counts, since
    // file://host and smb: load from a server too
    private static func isRemote(_ v: String?) -> Bool {
        guard let raw = v else { return false }
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if v.hasPrefix("http:") || v.hasPrefix("https:") || v.hasPrefix("//") || v.hasPrefix("ftp:")
            || v.contains(" http") || v.contains(",http") {
            return true
        }
        let url = QuoteURL.normalized(raw)
        if url.hasPrefix("//") { return true }
        guard let scheme = QuoteURL.scheme(url) else { return false }
        return scheme != "cid" && scheme != "data"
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

    // Rules and declarations that run code or load a URL the quote does not allow, or a cid: part that does not
    // travel with the message, are dropped
    func scoped(to scope: String, carried: (String) -> Bool = { _ in true }) -> String {
        sources.map { Self.scope(Self.items(Self.stripComments($0)), to: scope, carried: carried) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static let keptAtRules: Set<String> = [
        "font-face", "keyframes", "-webkit-keyframes", "-moz-keyframes", "counter-style", "font-feature-values", "property",
    ]
    private static let nestedAtRules: Set<String> = ["media", "supports", "container", "layer"]

    private static func scope(_ items: [Item], to scope: String, carried: (String) -> Bool) -> String {
        var out: [String] = []
        for case let .block(atName, prelude, body) in items {
            if let atName {
                if nestedAtRules.contains(atName) {
                    guard !QuoteCSS.isUnsafe(prelude, carried: carried) else { continue }
                    let inner = Self.scope(Self.items(body), to: scope, carried: carried)
                    if !inner.isEmpty { out.append("@\(atName)\(prelude.dropFirst(atName.count + 1)){\(inner)}") }
                } else if keptAtRules.contains(atName), !QuoteCSS.isUnsafe(prelude + "{" + body + "}", carried: carried) {
                    out.append(prelude + "{" + body + "}")
                }
                continue
            }
            guard !QuoteCSS.isUnsafe(prelude, carried: carried) else { continue }
            let selectors = HiddenMarkup.splitTopLevel(prelude, separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                .map { scopeSelector($0, scope) }
            guard !selectors.isEmpty else { continue }
            let declarations = QuoteCSS.safeDeclarations(body, carried: carried, entities: false)
            out.append(selectors.joined(separator: ", ") + "{" + declarations + "}")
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

// The URL checks of a quote. A value is read as a browser reads it: character references decoded, and whitespace and
// control characters (which browsers strip from a scheme) removed, so `java&#x09;script:` and `&#106;avascript:` are
// seen as `javascript:`.
// Why a deny list: the quote goes to recipients whose clients follow links such as webcal:, sms:, notes: or ms-word:,
// and dropping those targets loses working links. Only schemes that run code or carry a whole document are blocked.
// The reader's own URL policy is separate and unchanged.
enum QuoteURL {
    static let blockedSchemes: Set<String> = ["javascript", "vbscript", "livescript", "data", "blob", "about"]
    static let imageDataTypes = ["data:image/png", "data:image/jpeg", "data:image/jpg", "data:image/gif", "data:image/webp",
                                 "data:image/bmp"]

    // A URL with no scheme (relative, `#fragment`, `//host`) or one that is not blocked. imageData also allows a
    // raster picture in a data: URL, for an <img> source
    static func isSafe(_ value: String, imageData: Bool = false) -> Bool {
        let url = normalized(value)
        guard let scheme = scheme(url) else { return true }
        if !blockedSchemes.contains(scheme) { return true }
        return imageData && scheme == "data" && imageDataTypes.contains { url.hasPrefix($0 + ";") || url.hasPrefix($0 + ",") }
    }

    // Each candidate of a srcset is a URL followed by an optional size
    static func isSafeSourceSet(_ value: String) -> Bool {
        sourceSetURLs(value).allSatisfy { isSafe($0, imageData: true) }
    }

    static func hasLocalSource(sourceSet value: String) -> Bool {
        sourceSetURLs(value).contains(where: isLocalSource)
    }

    private static func sourceSetURLs(_ value: String) -> [String] {
        HiddenMarkup.splitTopLevel(QuoteText.decodeReferences(value), separator: ",").map { candidate in
            String(candidate.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isWhitespace })
        }
    }

    // Picture sources a recipient may load: web addresses, parts of the message, and pictures in the source itself
    static let webPictureSchemes: Set<String> = ["http", "https", "cid", "data"]

    // A picture source on the sender's machine or network: file:, smb: and every other non-web scheme, a drive letter
    // (`c:`), or a Windows network path (`\\server\share`).
    // Why: a quote or forward would have the recipient's client try to load it, which can send their Windows sign-in
    // to that server, and it shows the sender's file paths while never showing the picture
    static func isLocalSource(_ value: String) -> Bool {
        let url = normalized(value)
        if url.hasPrefix("\\") || url.hasPrefix("/\\") || url.hasPrefix("\\/") { return true }
        guard let scheme = scheme(url) else { return false }
        return !webPictureSchemes.contains(scheme)
    }

    // The Content-ID a `cid:` URL points at, or nil for any other URL
    static func cid(_ value: String) -> String? {
        let url = QuoteText.decodeReferences(value).trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.lowercased().hasPrefix("cid:") else { return nil }
        return contentID(String(url.dropFirst(4)))
    }

    // A Content-ID as the forward attaches it: percent-decoded, without angle brackets, lowercased
    static func contentID(_ id: String) -> String {
        let decoded = id.removingPercentEncoding ?? id
        return decoded.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n")).lowercased()
    }

    static func normalized(_ value: String) -> String {
        String(QuoteText.decodeReferences(value).lowercased().unicodeScalars.filter {
            !$0.properties.isWhitespace && $0.value >= 0x20 && $0.value != 0x7F
        })
    }

    static func scheme(_ url: String) -> String? {
        guard let end = url.firstIndex(where: { $0 == ":" || $0 == "/" || $0 == "?" || $0 == "#" }), url[end] == ":" else {
            return nil
        }
        return String(url[..<end])
    }
}

// The CSS checks of a quote: expressions, bindings, imports and URLs the quote does not allow
enum QuoteCSS {
    private static let activeNeedles = [
        "expression(", "-moz-binding", "behavior:", "behaviour:", "@import", "javascript:", "vbscript:", "livescript:",
        "data:text/html", "data:image/svg", "data:application",
    ]

    // A style attribute (entities: true, its character references decoded first) or a rule body with every unsafe
    // declaration removed. A style with none is returned unchanged
    static func safeDeclarations(_ style: String, carried: (String) -> Bool, entities: Bool = true) -> String {
        guard isUnsafe(style, carried: carried, entities: entities) else { return style }
        let text = entities ? QuoteText.decodeReferences(style) : style
        let kept = HiddenMarkup.splitTopLevel(text, separator: ";").filter {
            !isUnsafe($0, carried: carried, entities: false)
        }
        let joined = kept.joined(separator: ";")
        return entities ? joined.replacingOccurrences(of: "&", with: "&amp;") : joined
    }

    static func isUnsafe(_ css: String, carried: (String) -> Bool, entities: Bool = false) -> Bool {
        let text = unescaped(entities ? QuoteText.decodeReferences(css) : css)
        let compact = String(text.lowercased().unicodeScalars.filter {
            !$0.properties.isWhitespace && $0.value >= 0x20 && $0.value != 0x7F
        })
        if activeNeedles.contains(where: { compact.contains($0) }) { return true }
        var search = compact.startIndex..<compact.endIndex
        while let open = compact.range(of: "url(", range: search) {
            var arg = compact[open.upperBound...].prefix { $0 != ")" }
            if let quote = arg.first, quote == "\"" || quote == "'" {
                arg = arg.dropFirst()
                if arg.last == quote { arg = arg.dropLast() }
            }
            let url = String(arg)
            // Why: newsletters embed web fonts as data: URLs; a font cannot run code
            if !QuoteURL.isSafe(url, imageData: true) && !url.hasPrefix("data:font/") { return true }
            if QuoteURL.isLocalSource(url) { return true }
            if let id = QuoteURL.cid(url), !carried(id) { return true }
            search = open.upperBound..<compact.endIndex
        }
        return false
    }

    // CSS escapes undone (`\6a` and `\j` are both `j`) and comments removed, as a browser reads them
    private static func unescaped(_ css: String) -> String {
        guard css.contains("\\") || css.contains("/*") else { return css }
        let c = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < c.count {
            if c[i] == "/", i + 1 < c.count, c[i + 1] == "*" {
                var j = i + 2
                while j + 1 < c.count, !(c[j] == "*" && c[j + 1] == "/") { j += 1 }
                i = min(c.count, j + 2)
                continue
            }
            guard c[i] == "\\", i + 1 < c.count else { out.append(c[i]); i += 1; continue }
            var j = i + 1
            var hex = ""
            while j < c.count, hex.count < 6, c[j].properties.isASCIIHexDigit { hex.unicodeScalars.append(c[j]); j += 1 }
            if hex.isEmpty {
                out.append(c[i + 1])
                i += 2
                continue
            }
            if j < c.count, c[j].properties.isWhitespace { j += 1 }
            out.append(UInt32(hex, radix: 16).flatMap { Unicode.Scalar($0) } ?? "\u{FFFD}")
            i = j
        }
        return String(out)
    }
}

enum QuoteText {
    // Numeric references (with or without the closing semicolon) and named ones, including the HTML 5 names that
    // spell URL punctuation
    static func decodeReferences(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let c = Array(s.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < c.count {
            guard c[i] == "&" else { out.append(c[i]); i += 1; continue }
            var j = i + 1
            if j < c.count, c[j] == "#" {
                j += 1
                let hex = j < c.count && (c[j] == "x" || c[j] == "X")
                if hex { j += 1 }
                var digits = ""
                while j < c.count, digits.count < 10,
                      hex ? c[j].properties.isASCIIHexDigit : (0x30...0x39).contains(c[j].value) {
                    digits.unicodeScalars.append(c[j])
                    j += 1
                }
                if !digits.isEmpty {
                    let value = UInt32(digits, radix: hex ? 16 : 10).flatMap { Unicode.Scalar($0) } ?? "\u{FFFD}"
                    out.append(value)
                    if j < c.count, c[j] == ";" { j += 1 }
                    i = j
                    continue
                }
            } else {
                var name = ""
                while j < c.count, name.count < 32, c[j].isASCII,
                      c[j].properties.isAlphabetic || c[j].properties.numericType != nil {
                    name.unicodeScalars.append(c[j])
                    j += 1
                }
                if j < c.count, c[j] == ";", let decoded = namedURLPunctuation[name] ?? HTMLText.entity(name) {
                    out.append(contentsOf: decoded.unicodeScalars)
                    i = j + 1
                    continue
                }
            }
            out.append(c[i])
            i += 1
        }
        return String(out)
    }

    private static let namedURLPunctuation: [String: String] = [
        "colon": ":", "Tab": "\t", "NewLine": "\n", "sol": "/", "quest": "?", "num": "#", "lpar": "(", "rpar": ")",
        "period": ".", "comma": ",", "semi": ";", "excl": "!", "bsol": "\\",
    ]
}
