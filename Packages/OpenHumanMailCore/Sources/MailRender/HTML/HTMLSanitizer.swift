import Foundation
import MailTheme
import SwiftSoup

public struct SanitizerOptions: Sendable, Hashable {
    public enum Mode: Sendable, Hashable {
        case reader
        case compose
    }

    public var allowRemoteImages: Bool
    public var trackerHosts: Set<String>
    public var limits: RenderLimits
    public var mode: Mode
    public var trimBlankSpace: Bool
    // The message is a forward, so the first reply-style header starts the forwarded mail instead of quoted history
    public var isForward: Bool
    // The Content-IDs of the message's parts; a cid: picture outside this set shows its alt text. nil when unknown
    public var inlineContentIDs: Set<String>?
    // The reader writes inline pictures as `ohcid:<scope>/<id>` for the message's scope (`InlineParts.scope(for:)`),
    // so the shared WebKit cache never hands one message's picture to another. nil keeps the plain `ohcid:<id>` form
    public var inlinePartScope: String?

    public init(allowRemoteImages: Bool = false, trackerHosts: Set<String> = TrackerList.hosts,
                limits: RenderLimits = .default, mode: Mode = .reader, trimBlankSpace: Bool = true,
                isForward: Bool = false, inlineContentIDs: Set<String>? = nil, inlinePartScope: String? = nil) {
        self.inlinePartScope = inlinePartScope
        self.trimBlankSpace = trimBlankSpace
        self.isForward = isForward
        self.inlineContentIDs = inlineContentIDs
        self.allowRemoteImages = allowRemoteImages
        self.trackerHosts = trackerHosts
        self.limits = limits
        self.mode = mode
    }
}

public struct ColorContext: Sendable, Hashable {
    public var appearance: ThemeAppearance
    public var emailColors: EmailColors
    public var override: ColorOverride?
    public var canvas: ThemeColor
    public var text: ThemeColor
    public var link: ThemeColor

    public init(appearance: ThemeAppearance, emailColors: EmailColors, override: ColorOverride? = nil,
                canvas: ThemeColor, text: ThemeColor, link: ThemeColor) {
        self.appearance = appearance
        self.emailColors = emailColors
        self.override = override
        self.canvas = canvas
        self.text = text
        self.link = link
    }

    public init(theme: ThemeTokens, appearance: ThemeAppearance, emailColors: EmailColors, override: ColorOverride? = nil) {
        self.init(appearance: appearance, emailColors: emailColors, override: override, canvas: theme.bgCard,
                  text: theme.textPrimary, link: theme.accentText)
    }
}

public struct SanitizedHTML: Sendable, Equatable {
    public var headCSS: [String]
    public var bodyHTML: String
    public var bodyAttributes: String
    public var bodyClass: String
    public var bodyAttributeCSS: String
    public var remoteReferences: Int
    public var trackerReferences: Int
    public var blockedRemote: Int
    public var trackers: Int
    public var trackerDomains: [String]
    public var hasQuotedText: Bool
    public var tier: DarkModeTier
    public var treatment: ColorTreatment
    public var suspiciousLinks: [SuspiciousLink]
    public var inlineContentIDs: [String]
    public var textLength: Int
    public var isTruncated: Bool
    public var nestingLimited: Bool
}

public enum HTMLSanitizer {
    public static let version = 6

    static let allowedTags: Set<String> = [
        "a", "abbr", "acronym", "address", "article", "aside", "b", "bdi", "bdo", "big", "blockquote", "br",
        "caption", "center", "cite", "code", "col", "colgroup", "dd", "del", "details", "dfn", "div", "dl", "dt",
        "em", "figcaption", "figure", "font", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "i",
        "img", "ins", "kbd", "li", "main", "mark", "nav", "ol", "p", "pre", "q", "rp", "rt", "ruby", "s", "samp",
        "section", "small", "span", "strike", "strong", "sub", "summary", "sup", "table", "tbody", "td", "tfoot",
        "th", "thead", "time", "tr", "tt", "u", "ul", "var", "wbr",
    ]
    static let droppedWithContent: Set<String> = [
        "script", "style", "iframe", "frame", "frameset", "object", "embed", "applet", "param", "form", "input",
        "button", "select", "option", "optgroup", "datalist", "textarea", "base", "link", "meta", "title", "svg",
        "math", "template", "noembed", "noframes", "plaintext", "portal", "canvas", "slot", "map",
        "area", "source", "track", "keygen", "isindex", "head", "fencedframe",
        "selectedcontent", "frameset", "image",
    ]
    // Why: these hold visible text, so they render as their modern equivalent instead of being dropped
    static let renamedTags: [String: String] = ["xmp": "pre", "listing": "pre", "menu": "ul"]
    static let mediaTags: Set<String> = ["video", "audio", "picture"]
    static let voidTags: Set<String> = ["br", "col", "hr", "img", "wbr"]
    static let globalAttributes: Set<String> = [
        "style", "class", "id", "dir", "lang", "title", "align", "valign", "width", "height", "bgcolor", "role",
        "aria-label", "aria-hidden",
    ]
    static let tagAttributes: [String: Set<String>] = [
        "a": ["href", "name"],
        "img": ["src", "alt", "border", "hspace", "vspace"],
        "table": ["border", "cellpadding", "cellspacing", "background", "summary", "frame", "rules"],
        "td": ["colspan", "rowspan", "nowrap", "background", "scope", "headers", "abbr", "axis"],
        "th": ["colspan", "rowspan", "nowrap", "background", "scope", "headers", "abbr", "axis"],
        "tr": ["background"],
        "col": ["span"], "colgroup": ["span"],
        "ol": ["start", "type", "reversed"], "ul": ["type"], "li": ["value", "type"],
        "font": ["color", "face", "size"],
        "blockquote": ["type"],
        "details": ["open"],
        "time": ["datetime"], "del": ["datetime"], "ins": ["datetime"],
        "br": ["clear"], "hr": ["noshade", "size"],
    ]
    static let booleanAttributes: Set<String> = ["nowrap", "open", "reversed", "noshade"]
    static let numericAttributes: Set<String> = [
        "width", "height", "border", "cellpadding", "cellspacing", "hspace", "vspace", "colspan", "rowspan", "span",
        "start", "value", "size",
    ]
    static let foldableParents: Set<String> = [
        "div", "td", "th", "blockquote", "section", "article", "main", "li", "center", "dd", "aside", "header",
        "footer", "nav", "figure", "details",
    ]

    public static func sanitize(_ html: String, options: SanitizerOptions = SanitizerOptions(),
                                colors: ColorContext? = nil) -> SanitizedHTML {
        let (walker, nestingLimited) = walkDocument(html, options: options)
        let tier = walker.classifier.tier
        let treatment: ColorTreatment
        let transform: ColorTransform
        if let colors {
            treatment = DarkModePolicy.treatment(tier: tier, appearance: colors.appearance,
                                                 emailColors: colors.emailColors, override: colors.override)
            transform = ColorTransform(treatment: treatment)
        } else {
            treatment = .original
            transform = ColorTransform.identity
        }
        var writer = Writer(walker: walker, transform: transform, colors: treatment == .remapped ? colors : nil)
        let body = writer.write()
        return SanitizedHTML(
            headCSS: walker.stylesheets.map { CSSSerializer.serialize(CSSWriter.tokens(transform.apply($0))) }
                .filter { !$0.isEmpty },
            bodyHTML: body, bodyAttributes: writer.bodyAttributes, bodyClass: writer.bodyClass,
            bodyAttributeCSS: writer.bodyAttributeCSS,
            remoteReferences: walker.remote, trackerReferences: walker.remoteTrackers, blockedRemote: walker.blocked,
            trackers: walker.trackers, trackerDomains: walker.trackerDomains.sorted(), hasQuotedText: walker.quoted,
            tier: tier, treatment: treatment, suspiciousLinks: walker.links, inlineContentIDs: walker.inlineIDs,
            textLength: walker.textLength, isTruncated: walker.truncated, nestingLimited: nestingLimited)
    }

    // Why: keep the truncated input, nesting-limited copy, and parsed DOM scoped to parsing so they free before writing
    private static func walkDocument(_ html: String, options: SanitizerOptions) -> (walker: Walker, nestingLimited: Bool) {
        let (input, truncated) = NestingLimiter.truncated(html, maxBytes: options.limits.maxInputBytes)
        let (limited, nestingLimited) = NestingLimiter.limit(input, maxDepth: options.limits.maxNestingDepth,
                                                             maxTableDepth: options.limits.maxTableDepth)
        var walker = Walker(options: options)
        do {
            let document = try SwiftSoup.parse(limited)
            if let head = document.head() { walker.collectHead(head) }
            if let body = document.body() {
                walker.collectBody(body)
                walker.walk(body)
            }
        } catch {
            walker = Walker(options: options)
        }
        if truncated { walker.truncated = true }
        return (walker, nestingLimited)
    }

    struct Attributes {
        var pairs: [(key: String, value: String)] = []
        private let lookupElement: Element?

        init(_ element: Element, purpose: Walker.Purpose = .html) {
            lookupElement = purpose == .text ? element : nil
            guard purpose == .html else { return }
            for a in element.getAttributes()?.asList() ?? [] { pairs.append((a.getKey().lowercased(), a.getValue())) }
        }

        subscript(_ key: String) -> String {
            if let lookupElement { return (try? lookupElement.attr(key)) ?? "" }
            for p in pairs where p.key == key { return p.value }
            return ""
        }

        func contains(_ key: String) -> Bool {
            if let lookupElement { return lookupElement.hasAttr(key) }
            return pairs.contains { $0.key == key }
        }

        var isEmpty: Bool {
            if let lookupElement { return (lookupElement.getAttributes()?.size() ?? 0) == 0 }
            return pairs.isEmpty
        }
    }

    static let allowedAttributes: [String: Set<String>] = {
        var table: [String: Set<String>] = [:]
        for tag in allowedTags { table[tag] = globalAttributes.union(tagAttributes[tag] ?? []) }
        return table
    }()

    struct ImageSource {
        let decision: URLPolicy.Decision
        let isTracker: Bool
    }

    enum AttributeOp {
        case plain(String, String)
        case style
        case color(String, String)
    }

    struct OpenElement {
        var tag: String
        var attributes: [AttributeOp]
        var style: [CSSDeclaration]
        var hasDirectText = false
        var isLink = false
    }

    enum Op {
        case open(Int)
        case close(String)
        case text(String)
        case raw(String)
    }

    struct Frame {
        let children: [Node]
        var index = 0
        let closeTag: String?
        var insideQuote: Bool
        var foldOpen = false
        let wrappedInDetails: Bool
        let depth: Int
        let element: Int?
        let parentTag: String?
        let insideKeptBlank: Bool
    }

    struct OpenLink {
        let element: Int
        let href: String
        var text = ""
    }

    struct Walker {
        enum Purpose {
            case html
            case text
        }

        let options: SanitizerOptions
        let purpose: Purpose
        var ops: [Op] = []
        var elements: [OpenElement] = []
        var stylesheets: [[CSSItem]] = []
        var stylesheetBytes = 0
        var body: [CSSDeclaration] = []
        var bodyAttributes: [AttributeOp] = []
        var bodyBackground: String?
        var classifier = DarkModeClassifier()
        var remote = 0
        var remoteTrackers = 0
        var blocked = 0
        var trackers = 0
        var trackerDomains = Set<String>()
        var quoted = false
        var links: [SuspiciousLink] = []
        var inlineIDs: [String] = []
        var inlineIDSet = Set<String>()
        var textLength = 0
        var truncated = false
        var emittedElements = 0
        static let maxDepth = 512
        var seenVisible = false
        var contentSeen = false
        var forwardHeaderPassed = false
        let knownInlineIDs: Set<String>?
        var decoratedClasses = Set<String>()
        var openLinks: [OpenLink] = []
        var pendingLinkHref: String?
        var lastBlank = false
        var brRun = 0
        var cleanup: Bool { options.mode == .reader && options.trimBlankSpace }

        init(options: SanitizerOptions, purpose: Purpose = .html) {
            self.options = options
            self.purpose = purpose
            knownInlineIDs = options.inlineContentIDs.map { Set($0.map { InlineParts.normalize($0).lowercased() }) }
        }

        func isUnknownInlinePart(_ url: String) -> Bool {
            guard let known = knownInlineIDs, let id = InlineParts.unscopedContentID(fromString: url) else { return false }
            return !known.contains(id.lowercased())
        }

        mutating func collectHead(_ head: Element) {
            for child in head.children() {
                switch child.tagNameNormal() {
                case "style": collectStylesheet(child)
                case "meta": noteMeta(child)
                default: continue
                }
            }
        }

        mutating func noteMeta(_ meta: Element) {
            let attrs = Attributes(meta)
            classifier.noteMeta(name: attrs["name"], content: attrs["content"])
        }

        mutating func collectStylesheet(_ style: Element) {
            guard options.mode == .reader else { return }
            var css = ""
            for node in style.getChildNodes() {
                if let data = node as? DataNode { css += data.getWholeData() } else if let text = node as? TextNode { css += text.getWholeText() }
            }
            guard stylesheetBytes + css.utf8.count <= options.limits.maxStylesheetBytes else { return }
            stylesheetBytes += css.utf8.count
            var sanitizer = cssSanitizer(scoped: true)
            let items = sanitizer.stylesheet(css)
            merge(sanitizer.stats)
            if sanitizer.stats.hasDarkMediaQuery { classifier.noteDarkMediaQuery() }
            classifier.note(items)
            noteDecoratedClasses(items)
            if !items.isEmpty { stylesheets.append(items) }
        }

        func cssSanitizer(scoped: Bool) -> CSSSanitizer {
            var s = CSSSanitizer(allowRemoteImages: options.allowRemoteImages || options.mode == .compose,
                                 scopeSelectors: scoped, trackerHosts: options.trackerHosts)
            s.composeURLs = options.mode == .compose
            if options.mode == .reader { s.inlinePartScope = options.inlinePartScope }
            return s
        }

        mutating func merge(_ stats: CSSSanitizeStats) {
            remote += stats.remoteReferences
            remoteTrackers += stats.trackers
            trackers += stats.trackers
            blocked += stats.blockedRemote - stats.trackers
            for id in stats.inlineContentIDs where inlineIDSet.insert(id).inserted { inlineIDs.append(id) }
            for host in stats.trackerHosts { if let domain = RegistrableDomain.of(host) { trackerDomains.insert(domain) } }
        }

        mutating func collectBody(_ body: Element) {
            guard options.mode == .reader else { return }
            for attribute in body.getAttributes()?.asList() ?? [] {
                let key = attribute.getKey().lowercased()
                let value = attribute.getValue()
                guard value.utf8.count <= options.limits.maxStyleAttributeLength else { continue }
                switch key {
                case "style":
                    var sanitizer = cssSanitizer(scoped: false)
                    let declarations = sanitizer.declarations(value)
                    merge(sanitizer.stats)
                    classifier.note(declarations)
                    self.body += declarations
                case "bgcolor", "text":
                    classifier.noteAttribute(key, value: value)
                    bodyAttributes.append(.color(key, value))
                case "background":
                    classifier.noteAttribute(key, value: value)
                    if let url = imageURL(value, known: nil) { bodyBackground = url }
                case "dir":
                    if ["ltr", "rtl", "auto"].contains(value.lowercased()) { bodyAttributes.append(.plain("dir", value.lowercased())) }
                case "lang":
                    bodyAttributes.append(.plain("lang", value))
                case "class":
                    if let classes = filteredClasses(value) { bodyAttributes.append(.plain("class", classes)) }
                default:
                    continue
                }
            }
        }

        mutating func walk(_ body: Element) {
            var stack = [Frame(children: body.getChildNodes(), closeTag: nil, insideQuote: false, wrappedInDetails: false,
                               depth: 0, element: nil, parentTag: "body", insideKeptBlank: false)]
            while !stack.isEmpty {
                let top = stack.count - 1
                if stack[top].index >= stack[top].children.count || truncated {
                    let frame = stack.removeLast()
                    if frame.foldOpen { ops.append(.raw("</details>")) }
                    if let tag = frame.closeTag {
                        ops.append(.close(tag))
                        if !openLinks.isEmpty { closeLinkText(tag, element: frame.element) }
                    }
                    if frame.wrappedInDetails { ops.append(.raw("</details>")) }
                    continue
                }
                let node = stack[top].children[stack[top].index]
                stack[top].index += 1
                if let text = node as? TextNode {
                    emitText(text.getWholeText(), into: stack[top].element)
                } else if let element = node as? Element {
                    visit(element, stack: &stack)
                }
            }
        }

        mutating func emitText(_ text: String, into element: Int?) {
            guard !text.isEmpty else { return }
            if cleanup {
                if Self.hasVisibleCharacter(text) {
                    seenVisible = true
                    contentSeen = true
                    lastBlank = false
                    brRun = 0
                } else if !seenVisible, element == nil, !text.unicodeScalars.allSatisfy({ $0.value < 128 }) {
                    return
                }
            } else if !contentSeen, options.mode == .reader, Self.hasVisibleCharacter(text) {
                contentSeen = true
            }
            ops.append(.text(text))
            guard purpose == .html else { return }
            if !openLinks.isEmpty { appendLinkText(text) }
            if let element, !elements[element].hasDirectText, text.utf8.contains(where: { $0 > 32 }) {
                elements[element].hasDirectText = true
            }
            textLength += text.utf16.count
        }

        mutating func visit(_ element: Element, stack: inout [Frame]) {
            let top = stack.count - 1
            let frame = stack[top]
            var tag = element.tagNameNormal()
            if tag == "style" {
                if purpose == .html { collectStylesheet(element) }
                return
            }
            if tag == "meta" {
                if purpose == .html { noteMeta(element) }
                return
            }
            if HTMLSanitizer.droppedWithContent.contains(tag) { return }
            if tag == "dialog", !element.hasAttr("open") { return }
            if let renamed = HTMLSanitizer.renamedTags[tag] { tag = renamed }
            if HTMLSanitizer.mediaTags.contains(tag) {
                if tag == "picture" {
                    stack.append(Frame(children: element.getChildNodes(), closeTag: nil, insideQuote: frame.insideQuote,
                                       wrappedInDetails: false, depth: frame.depth + 1, element: frame.element,
                                       parentTag: frame.parentTag, insideKeptBlank: frame.insideKeptBlank))
                } else {
                    ops.append(.raw("<span class=\"oh-placeholder\">(media not shown)</span>"))
                    contentSeen = true
                }
                return
            }
            guard frame.depth < Self.maxDepth else {
                emitText((try? element.text()) ?? "", into: frame.element)
                return
            }
            let attrs = Attributes(element, purpose: purpose)
            if cleanup, tag != "img", Self.isHidden(attrs) {
                if purpose == .html { noteDroppedHidden(element, attrs: attrs) }
                return
            }
            guard HTMLSanitizer.allowedTags.contains(tag) else {
                stack.append(Frame(children: element.getChildNodes(), closeTag: nil, insideQuote: frame.insideQuote,
                                   wrappedInDetails: false, depth: frame.depth + 1, element: frame.element,
                                   parentTag: frame.parentTag, insideKeptBlank: frame.insideKeptBlank))
                return
            }
            var source: ImageSource?
            if tag == "img" {
                let decision = URLPolicy.classify(attrs["src"], context: options.mode == .compose ? .composeImage : .image)
                var isTracker = false
                if case .remote(let url) = decision { isTracker = TrackerList.isTracker(url: url, in: options.trackerHosts) }
                if isTracker || isTrackingPixel(attrs) {
                    if purpose == .html {
                        trackers += 1
                        if case .remote(let url) = decision {
                            remote += 1
                            remoteTrackers += 1
                            noteTrackerDomain(url)
                        }
                    }
                    return
                }
                if cleanup, !options.allowRemoteImages, case .remote = decision {
                    if purpose == .html {
                        remote += 1
                        blocked += 1
                    }
                    emitBlockedImageAlt(attrs["alt"])
                    return
                }
                if options.mode == .reader, case .allow(let url) = decision, isUnknownInlinePart(url) {
                    emitBlockedImageAlt(attrs["alt"])
                    return
                }
                if purpose == .html { source = ImageSource(decision: decision, isTracker: isTracker) }
                contentSeen = true
            }
            emittedElements += 1
            if emittedElements > options.limits.maxElements { truncated = true; return }
            var keptBlank = false
            if cleanup {
                let wasBlank = lastBlank
                if trimmedAsBlank(element, tag: tag, attrs: attrs, insideKeptBlank: frame.insideKeptBlank) { return }
                if lastBlank, !wasBlank { keptBlank = true }
            }

            // Why: a fold with nothing visible above it would hide the whole message, as in a forward with no comment.
            // A forward's first header still uses up the hint then, so history nested in the forwarded mail folds
            var insideQuote = frame.insideQuote
            if options.mode == .reader, !insideQuote, contentSeen || options.isForward && !forwardHeaderPassed,
               isRestFoldMarker(element, tag: tag, attrs: attrs),
               frame.parentTag.map({ $0 == "body" || HTMLSanitizer.foldableParents.contains($0) }) ?? true,
               !passForwardHeader(element) {
                quoted = true
                ops.append(.raw(Self.detailsOpen(signature: false)))
                stack[top].foldOpen = true
                stack[top].insideQuote = true
                insideQuote = true
            }
            var wrap = false
            if options.mode == .reader, !insideQuote {
                let history = isQuotedHistory(tag: tag, attrs: attrs)
                let forwarded = history && (contentSeen || options.isForward) && isForwarded(element, tag: tag)
                // Why: a Gmail or Apple Mail forward header is quoted history, so Outlook headers inside it are older mail,
                // unless its subject says the quoted mail is itself a forward
                if history {
                    forwardHeaderPassed = !(options.isForward && forwarded
                        && headerForwardsAForward(element, followingMarkers: false))
                }
                if contentSeen {
                    if history, !forwarded {
                        wrap = true
                        ops.append(.raw(Self.detailsOpen(signature: false)))
                    } else if isSignature(tag: tag, attrs: attrs) {
                        wrap = true
                        ops.append(.raw(Self.detailsOpen(signature: true)))
                    }
                    if wrap { quoted = true }
                }
            }
            let index = elements.count
            if purpose == .html {
                elements.append(open(element, tag: tag, attrs: attrs, source: source))
            } else {
                elements.append(OpenElement(tag: tag, attributes: [], style: []))
            }
            ops.append(.open(index))
            if !openLinks.isEmpty, Self.textBreakTags.contains(tag) { appendLinkText(" ") }
            if let href = pendingLinkHref {
                pendingLinkHref = nil
                openLinks.append(OpenLink(element: index, href: href))
            }
            if HTMLSanitizer.voidTags.contains(tag) {
                if wrap { ops.append(.raw("</details>")) }
                return
            }
            stack.append(Frame(children: element.getChildNodes(), closeTag: tag, insideQuote: insideQuote || wrap,
                               wrappedInDetails: wrap, depth: frame.depth + 1, element: index, parentTag: tag,
                               insideKeptBlank: frame.insideKeptBlank || keptBlank))
        }

        // Why: in a forward the first header starts the forwarded mail. Header markers that follow it before any text
        // (Outlook writes `appendonsend`, a rule and `divRplyFwdMsg` together) belong to the same header
        mutating func passForwardHeader(_ element: Element) -> Bool {
            guard options.isForward, !forwardHeaderPassed else { return false }
            forwardHeaderPassed = !headerForwardsAForward(element, followingMarkers: true)
            contentSeen = false
            return true
        }

        // Why: when a forward header's subject is itself a forward ("FW: FW: x", "Fwd: FW: x"), the next header starts
        // the inner forwarded mail and must not fold. Outlook splits one header over markers and a rule, so those count
        func headerForwardsAForward(_ element: Element, followingMarkers: Bool) -> Bool {
            var candidate = element
            for _ in 0..<4 {
                let text = Self.boundedText(of: candidate, limit: 2000, keepLines: true)
                if let subject = Self.headerSubject(text) { return ForwardSubject.isForward(subject) }
                guard followingMarkers, let next = try? candidate.nextElementSibling() else { return false }
                let tag = next.tagNameNormal()
                guard tag == "hr" || isRestFoldMarker(next, tag: tag, attrs: Attributes(next, purpose: purpose)) else {
                    return false
                }
                candidate = next
            }
            return false
        }

        static let subjectLabels = ["subject:", "betreff:", "objet :", "objet:", "asunto:", "oggetto:", "assunto:"]

        // The subject line among the first lines of a header, as in "Subject: FW: Venue"
        static func headerSubject(_ text: String) -> String? {
            for line in text.split(separator: "\n").prefix(12) {
                let trimmed = line.drop(while: \.isWhitespace)
                let lower = trimmed.prefix(9).lowercased()
                if let label = subjectLabels.first(where: { lower.hasPrefix($0) }) {
                    return String(trimmed.dropFirst(label.count))
                }
            }
            return nil
        }

        mutating func emitBlockedImageAlt(_ alt: String) {
            guard alt.utf8.count <= options.limits.maxAttributeLength else { return }
            let text = alt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard Self.hasVisibleCharacter(text) else { return }
            emittedElements += 1
            if emittedElements > options.limits.maxElements { truncated = true; return }
            ops.append(.raw("<span class=\"oh-placeholder\">"))
            ops.append(.text(text))
            ops.append(.raw("</span>"))
            if purpose == .html { textLength += text.utf16.count }
            seenVisible = true
            contentSeen = true
            lastBlank = false
            brRun = 0
        }

        static let blankBlockTags: Set<String> = [
            "p", "div", "tr", "table", "center", "section", "article", "header", "footer",
        ]
        static let contentTags: Set<String> = [
            "img", "hr", "picture", "video", "audio", "li", "details", "iframe", "object", "embed", "canvas", "svg",
        ]
        static let spacerRow = "<tr><td height=\"16\"></td></tr>"

        mutating func noteDroppedHidden(_ element: Element, attrs: Attributes) {
            let style = attrs["style"]
            if !style.isEmpty, style.utf8.count <= options.limits.maxStyleAttributeLength {
                var sanitizer = cssSanitizer(scoped: false)
                let declarations = sanitizer.declarations(style)
                merge(sanitizer.stats)
                classifier.note(declarations)
            }
            guard let images = try? element.getElementsByTag("img") else { return }
            for image in images {
                let imgAttrs = Attributes(image)
                let decision = URLPolicy.classify(imgAttrs["src"], context: .image)
                var isTracker = false
                if case .remote(let url) = decision { isTracker = TrackerList.isTracker(url: url, in: options.trackerHosts) }
                guard isTracker || isTrackingPixel(imgAttrs) else { continue }
                trackers += 1
                if case .remote(let url) = decision {
                    remote += 1
                    remoteTrackers += 1
                    noteTrackerDomain(url)
                }
            }
        }

        mutating func trimmedAsBlank(_ element: Element, tag: String, attrs: Attributes, insideKeptBlank: Bool) -> Bool {
            if insideKeptBlank { return false }
            if tag == "br" {
                if !seenVisible { return true }
                brRun += 1
                return brRun > 2
            }
            if tag == "img" || tag == "hr" {
                seenVisible = true
                lastBlank = false
                brRun = 0
                return false
            }
            brRun = 0
            guard Self.blankBlockTags.contains(tag), Self.isBlank(element, decorated: decoratedClasses) else {
                lastBlank = false
                return false
            }
            if !seenVisible || lastBlank { return true }
            lastBlank = true
            switch tag {
            case "tr":
                ops.append(.raw(Self.spacerRow))
                return true
            case "p", "div":
                guard Self.isSizedSpacer(attrs) else { return false }
                ops.append(.raw("<\(tag)>&nbsp;</\(tag)>"))
                return true
            default:
                return true
            }
        }

        static func isSizedSpacer(_ attrs: Attributes) -> Bool {
            if !attrs["height"].isEmpty { return true }
            let style = styleMap(attrs["style"])
            return style["height"] != nil || style["min-height"] != nil || style["line-height"] != nil
                || style["padding-top"] != nil || style["padding-bottom"] != nil || style["padding"] != nil
                || style["margin-top"] != nil || style["margin-bottom"] != nil
        }

        static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
            if scalar.value > 0x20 && scalar.value < 0x7F { return false }
            if scalar.properties.isWhitespace { return true }
            switch scalar.value {
            case 0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180E, 0x200B...0x200F,
                 0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0:
                return true
            default:
                return false
            }
        }

        static func hasVisibleCharacter(_ text: String) -> Bool {
            text.unicodeScalars.contains { !isInvisible($0) }
        }

        static func isBlank(_ element: Element, decorated: Set<String> = []) -> Bool {
            var stack: [Node] = [element]
            var visited = 0
            while let node = stack.popLast() {
                visited += 1
                if visited > 2000 { return false }
                if let text = node as? TextNode {
                    if hasVisibleCharacter(text.getWholeText()) { return false }
                } else if let el = node as? Element {
                    if contentTags.contains(el.tagNameNormal()) { return false }
                    for attribute in el.getAttributes()?.asList() ?? [] {
                        switch attribute.getKey().lowercased() {
                        case "bgcolor", "background", "id": return false
                        case "border":
                            let value = attribute.getValue()
                            if value != "0", !value.isEmpty { return false }
                        case "style":
                            let lower = attribute.getValue().lowercased()
                            if lower.contains("background") || lower.contains("border") { return false }
                        case "class":
                            guard !decorated.isEmpty else { break }
                            let classes = attribute.getValue().lowercased().split(whereSeparator: \.isWhitespace)
                            if classes.contains(where: { decorated.contains(String($0)) }) { return false }
                        default: break
                        }
                    }
                    stack.append(contentsOf: el.getChildNodes())
                }
            }
            return true
        }

        static func styleMap(_ raw: String) -> [String: String] {
            var result: [String: String] = [:]
            let cleaned = raw.lowercased().replacingOccurrences(of: "!important", with: "")
            for part in cleaned.split(separator: ";") {
                guard let colon = part.firstIndex(of: ":") else { continue }
                let key = part[..<colon].trimmingCharacters(in: .whitespaces)
                let value = part[part.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                result[key] = value
            }
            return result
        }

        static func isZero(_ value: String?) -> Bool {
            guard var value else { return false }
            while let last = value.last, last.isLetter || last == "%" { value.removeLast() }
            return Double(value.trimmingCharacters(in: .whitespaces)) == 0
        }

        // Why: `mso-hide:all` alone hides in Outlook only, so it counts only next to another hiding declaration
        static func isHidden(_ attrs: Attributes) -> Bool {
            if attrs.contains("hidden") { return true }
            let raw = attrs["style"]
            guard !raw.isEmpty, attrs["class"].isEmpty, attrs["id"].isEmpty else { return false }
            guard mayContainHidingProperty(raw) else { return false }
            let s = styleMap(raw)
            let overflowHidden = ["overflow", "overflow-x", "overflow-y"].contains { s[$0] == "hidden" || s[$0] == "clip" }
            let displayNone = s["display"] == "none"
            if displayNone || s["visibility"] == "hidden" || s["visibility"] == "collapse" { return true }
            if overflowHidden, isZero(s["max-height"]) || isZero(s["height"]) { return true }
            if isZero(s["opacity"]), isZero(s["font-size"]) { return true }
            if s["mso-hide"] == "all",
               displayNone || overflowHidden || isZero(s["max-height"]) || isZero(s["height"]) || isZero(s["font-size"])
                || isZero(s["opacity"]) {
                return true
            }
            return false
        }

        private static func matchesLowerASCII(_ bytes: String.UTF8View, start: String.UTF8View.Index, _ target: StaticString) -> Bool {
            target.withUTF8Buffer { expected in
                var idx = start
                for b in expected {
                    let c = bytes[idx]
                    let lower = (c >= 65 && c <= 90) ? c + 32 : c
                    if lower != b { return false }
                    bytes.formIndex(after: &idx)
                }
                return true
            }
        }

        private static func mayContainHidingProperty(_ raw: String) -> Bool {
            let bytes = raw.utf8
            var i = bytes.startIndex
            let end = bytes.endIndex
            while i < end {
                var segEnd = i
                while segEnd < end, bytes[segEnd] != 59 { bytes.formIndex(after: &segEnd) }
                var colon = i
                var hasSpecial = false
                while colon < segEnd, bytes[colon] != 58 {
                    let b = bytes[colon]
                    if b >= 0x80 || b == 33 { hasSpecial = true }
                    bytes.formIndex(after: &colon)
                }
                if colon < segEnd {
                    if hasSpecial { return true }
                    var keyStart = i
                    while keyStart < colon, bytes[keyStart] == 32 || bytes[keyStart] == 9 { bytes.formIndex(after: &keyStart) }
                    var keyEnd = colon
                    while keyEnd > keyStart {
                        let prev = bytes.index(before: keyEnd)
                        if bytes[prev] == 32 || bytes[prev] == 9 { keyEnd = prev } else { break }
                    }
                    switch bytes.distance(from: keyStart, to: keyEnd) {
                    case 7:
                        if matchesLowerASCII(bytes, start: keyStart, "display")
                            || matchesLowerASCII(bytes, start: keyStart, "opacity") { return true }
                    case 8:
                        if matchesLowerASCII(bytes, start: keyStart, "overflow")
                            || matchesLowerASCII(bytes, start: keyStart, "mso-hide") { return true }
                    case 10:
                        if matchesLowerASCII(bytes, start: keyStart, "visibility")
                            || matchesLowerASCII(bytes, start: keyStart, "overflow-x")
                            || matchesLowerASCII(bytes, start: keyStart, "overflow-y") { return true }
                    default:
                        break
                    }
                }
                if segEnd < end { bytes.formIndex(after: &segEnd) }
                i = segEnd
            }
            return false
        }

        static func detailsOpen(signature: Bool) -> String {
            signature
                ? "<details class=\"oh-quoted oh-signature\"><summary title=\"Show signature\">\u{2022}\u{2022}\u{2022}</summary>"
                : "<details class=\"oh-quoted\"><summary title=\"Show quoted text\">\u{2022}\u{2022}\u{2022}</summary>"
        }

        mutating func open(_ element: Element, tag: String, attrs: Attributes, source: ImageSource?) -> OpenElement {
            var result = OpenElement(tag: tag, attributes: [], style: [])
            let allowed = HTMLSanitizer.allowedAttributes[tag] ?? HTMLSanitizer.globalAttributes
            let limits = options.limits
            var hasHref = false
            for (key, value) in attrs.pairs {
                guard allowed.contains(key) else { continue }
                let isDataImage = (key == "src" || key == "background") && value.prefix(5).lowercased() == "data:"
                let maxLength = key == "style" ? limits.maxStyleAttributeLength
                    : isDataImage ? limits.maxDataURLLength : limits.maxAttributeLength
                guard value.utf8.count <= maxLength else { continue }
                switch key {
                case "style":
                    var sanitizer = cssSanitizer(scoped: false)
                    let declarations = sanitizer.declarations(value)
                    merge(sanitizer.stats)
                    classifier.note(declarations, link: tag == "a")
                    if !declarations.isEmpty {
                        result.style += declarations
                        result.attributes.append(.style)
                    }
                case "href":
                    guard case .allow(let url) = URLPolicy.classify(value, context: .link) else { continue }
                    result.attributes.append(.plain("href", url))
                    hasHref = true
                    if options.mode == .reader, tag == "a" { pendingLinkHref = url }
                case "src", "background":
                    let known = key == "src" ? source : nil
                    if let url = imageURL(value, known: known) {
                        result.attributes.append(.plain(key, url))
                    } else if key == "src", tag == "img", options.mode == .reader, case .remote? = known?.decision {
                        result.attributes.append(.plain("class", "oh-blocked"))
                    }
                    if key == "background" { classifier.noteAttribute("background", value: value) }
                case "bgcolor", "color":
                    classifier.noteAttribute(key, value: value)
                    result.attributes.append(.color(key, value))
                case "id":
                    if !value.lowercased().hasPrefix("oh-") { result.attributes.append(.plain("id", value)) }
                case "class":
                    if let classes = filteredClasses(value) { result.attributes.append(.plain("class", classes)) }
                case "dir":
                    if ["ltr", "rtl", "auto"].contains(value.lowercased()) { result.attributes.append(.plain("dir", value.lowercased())) }
                default:
                    if HTMLSanitizer.booleanAttributes.contains(key) {
                        result.attributes.append(.plain(key, ""))
                    } else if HTMLSanitizer.numericAttributes.contains(key) {
                        result.attributes.append(.plain(key, Self.clampedNumeric(value)))
                    } else {
                        result.attributes.append(.plain(key, value))
                    }
                }
            }
            if tag == "img" { result.style = ImageFit.fitted(result.style, widthAttribute: attrs["width"]) }
            if tag == "a", hasHref {
                result.attributes.append(.plain("rel", "noopener noreferrer"))
                result.isLink = true
            }
            let classes = result.attributes.compactMap { op -> String? in if case .plain("class", let v) = op { return v }; return nil }
            if classes.count > 1 {
                result.attributes.removeAll { if case .plain("class", _) = $0 { return true }; return false }
                result.attributes.append(.plain("class", classes.joined(separator: " ")))
            }
            return result
        }

        mutating func noteTrackerDomain(_ url: String) {
            if let host = URLPolicy.httpParts(url)?.host, let domain = RegistrableDomain.of(host) { trackerDomains.insert(domain) }
        }

        mutating func imageURL(_ value: String, known: ImageSource?) -> String? {
            let decision = known?.decision ?? URLPolicy.classify(value, context: options.mode == .compose ? .composeImage : .image)
            switch decision {
            case .allow(let url):
                if options.mode == .reader, isUnknownInlinePart(url) { return nil }
                guard let id = InlineParts.unscopedContentID(fromString: url) else { return url }
                if inlineIDSet.insert(id).inserted { inlineIDs.append(id) }
                if options.mode == .reader, let scope = options.inlinePartScope {
                    return InlineParts.urlString(forContentID: id, scope: scope)
                }
                return url
            case .remote(let url):
                remote += 1
                if known?.isTracker ?? TrackerList.isTracker(url: url, in: options.trackerHosts) {
                    remoteTrackers += 1
                    trackers += 1
                    noteTrackerDomain(url)
                    return nil
                }
                if options.allowRemoteImages || options.mode == .compose { return url }
                blocked += 1
                return nil
            case .reject:
                return nil
            }
        }

        func filteredClasses(_ value: String) -> String? {
            let bytes = value.utf8
            var spaces = 0, previous: UInt8 = 32, ours = false, ok = !value.isEmpty
            var last2: (UInt8, UInt8) = (0, 0)
            for b in bytes {
                if b == 32 { spaces += 1; if previous == 32 { ok = false } }
                if b == 9 || b == 10 || b == 12 || b == 13 { ok = false }
                if b == 45, last2.0 | 0x20 == 111, last2.1 | 0x20 == 104 { ours = true }
                last2 = (last2.1, b)
                previous = b
            }
            if ok, !ours, previous != 32, bytes.first != 32, spaces < options.limits.maxClasses { return value }
            let classes = value.split(whereSeparator: \.isWhitespace)
                .filter { !$0.lowercased().hasPrefix("oh-") }
                .prefix(options.limits.maxClasses)
            return classes.isEmpty ? nil : classes.joined(separator: " ")
        }

        static func clampedNumeric(_ value: String) -> String {
            if value.utf8.count <= 4, value.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) { return value }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, digits.count == trimmed.count || trimmed.dropFirst(digits.count).lowercased() == "px" else {
                return value
            }
            guard digits.count <= 5, let n = Int(digits) else { return "10000" }
            return n > 10_000 ? "10000" : trimmed
        }

        func isTrackingPixel(_ img: Attributes) -> Bool {
            let width = Self.pixels(img["width"])
            let height = Self.pixels(img["height"])
            if let width, let height, width <= 1, height <= 1 { return true }
            if width == 0 || height == 0 { return true }
            let rawStyle = img["style"]
            guard !rawStyle.isEmpty else { return false }
            let style = rawStyle.lowercased().filter { !$0.isWhitespace }
            if style.contains("display:none") || style.contains("visibility:hidden") || style.contains("opacity:0;")
                || style.hasSuffix("opacity:0") || style.contains("max-height:0") || style.contains("max-width:0") {
                return true
            }
            if Self.styleDimension(style, "width") ?? 2 <= 1, Self.styleDimension(style, "height") ?? 2 <= 1 { return true }
            return false
        }

        static func pixels(_ value: String) -> Double? {
            let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
            let number = trimmed.hasSuffix("px") ? String(trimmed.dropLast(2)) : trimmed
            return Double(number)
        }

        static func styleDimension(_ compactStyle: String, _ property: String) -> Double? {
            for declaration in compactStyle.split(separator: ";") {
                let parts = declaration.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0] == Substring(property) else { continue }
                return pixels(String(parts[1]))
            }
            return nil
        }

        func isQuotedHistory(tag: String, attrs: Attributes) -> Bool {
            if tag == "blockquote", attrs["type"].lowercased() == "cite" { return true }
            if tag == "div" {
                let classes = attrs["class"].lowercased().split(whereSeparator: \.isWhitespace)
                if classes.contains("gmail_quote") || classes.contains("yahoo_quoted") { return true }
            }
            return false
        }

        // Gmail, Apple Mail and Thunderbird write these in the sender's language
        static let forwardMarkers = [
            "forwarded message", "weitergeleitete nachricht", "weitergeleiteten nachricht", "message transféré",
            "message réexpédié", "mensaje reenviado", "messaggio inoltrato", "mensagem encaminhada",
            "mensagem reencaminhada", "doorgestuurd bericht", "vidarebefordrat", "videresendt", "välitetty viesti",
            "przekazana dalej", "пересылаемое сообщение", "переадресованного сообщения", "пересланное сообщение",
            "転送されたメッセージ", "转发的邮件", "轉寄的郵件", "전달된 메시지",
        ]

        static func hasForwardMarker(_ text: String) -> Bool {
            let lower = text.lowercased()
            return forwardMarkers.contains { lower.contains($0) }
        }

        func isForwarded(_ element: Element, tag: String) -> Bool {
            if Self.hasForwardMarker(Self.boundedText(of: element, limit: 300)) { return true }
            if tag == "blockquote", let previous = try? element.previousElementSibling(),
               Self.hasForwardMarker(Self.boundedText(of: previous, limit: 200, fromEnd: true)) {
                return true
            }
            return false
        }

        func isSignature(tag: String, attrs: Attributes) -> Bool {
            guard tag == "div" || tag == "pre", !attrs.isEmpty else { return false }
            let classes = attrs["class"].lowercased().split(whereSeparator: \.isWhitespace)
            if classes.contains("gmail_signature") || classes.contains("moz-signature") { return true }
            if attrs["data-smartmail"] == "gmail_signature" { return true }
            return tag == "div" && attrs["id"] == "Signature"
        }

        func isRestFoldMarker(_ element: Element, tag: String, attrs: Attributes) -> Bool {
            guard tag == "div" || tag == "hr" else { return false }
            if isFoldMarker(element, tag: tag, attrs: attrs) { return true }
            guard tag == "div", attrs.isEmpty else { return false }
            var candidate = element
            for _ in 0..<3 {
                let children = candidate.children()
                guard children.size() == 1, let only = children.first(),
                      !candidate.ownText().contains(where: { !$0.isWhitespace }) else { return false }
                candidate = only
                let childTag = candidate.tagNameNormal()
                let childAttrs = Attributes(candidate, purpose: purpose)
                if isFoldMarker(candidate, tag: childTag, attrs: childAttrs) { return true }
                guard childTag == "div", childAttrs.isEmpty else { return false }
            }
            return false
        }

        func isFoldMarker(_ element: Element, tag: String, attrs: Attributes) -> Bool {
            let id = attrs["id"]
            if id == "divRplyFwdMsg" || id == "appendonsend" { return true }
            if tag == "hr", id == "stopSpelling" { return true }
            if tag == "div" {
                let style = attrs["style"]
                guard !style.isEmpty else { return false }
                let compact = style.lowercased().filter { !$0.isWhitespace }
                if compact.contains("border-top:solid") {
                    let head = Self.boundedText(of: element, limit: 300)
                    return head.hasPrefix("From:") && Self.headerFields.contains { head.contains($0) }
                }
            }
            return false
        }

        // Why: a section that only starts with "From:" is not a reply header unless another header line follows
        static let headerFields = ["Sent:", "Date:", "Subject:"]

        static let textBreakTags: Set<String> = [
            "br", "p", "div", "li", "ul", "ol", "dl", "dt", "dd", "table", "tr", "td", "th", "tbody", "thead", "tfoot",
            "caption", "blockquote", "pre", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "section", "article", "aside",
            "header", "footer", "nav", "main", "center", "address", "figure", "figcaption", "details", "summary",
        ]

        // Why: reads at most `limit` characters instead of the element's whole text, which nested containers repeat
        static func boundedText(of root: Element, limit: Int, fromEnd: Bool = false, keepLines: Bool = false) -> String {
            var scalars: [Unicode.Scalar] = []
            var pendingSpace = false
            var pendingLine = false
            var stack: [Node?] = []
            func push(_ children: [Node]) {
                if fromEnd {
                    for child in children { stack.append(child) }
                } else {
                    for child in children.reversed() { stack.append(child) }
                }
            }
            push(root.getChildNodes())
            var visited = 0
            func take(_ scalar: Unicode.Scalar) -> Bool {
                if scalar.properties.isWhitespace {
                    pendingSpace = true
                    return true
                }
                if pendingLine, !scalars.isEmpty {
                    scalars.append("\n")
                } else if pendingSpace, !scalars.isEmpty {
                    scalars.append(" ")
                }
                pendingSpace = false
                pendingLine = false
                scalars.append(scalar)
                return scalars.count < limit
            }
            scan: while scalars.count < limit, visited < 4000, let item = stack.popLast() {
                visited += 1
                guard let node = item else {
                    pendingSpace = true
                    if keepLines { pendingLine = true }
                    continue
                }
                if let text = node as? TextNode {
                    let view = text.getWholeText().unicodeScalars
                    if fromEnd {
                        for scalar in view.reversed() {
                            if !take(scalar) { break scan }
                        }
                    } else {
                        for scalar in view {
                            if !take(scalar) { break scan }
                        }
                    }
                } else if let element = node as? Element {
                    let breaks = textBreakTags.contains(element.tagNameNormal())
                    if breaks {
                        pendingSpace = true
                        if keepLines { pendingLine = true }
                        stack.append(nil)
                    }
                    push(element.getChildNodes())
                }
            }
            if fromEnd { scalars.reverse() }
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars)
            return String(view)
        }

        static let maxLinkTextBytes = 8192

        mutating func appendLinkText(_ text: String) {
            for i in openLinks.indices where openLinks[i].text.utf8.count < Self.maxLinkTextBytes {
                openLinks[i].text += text.utf8.count <= Self.maxLinkTextBytes ? text : String(text.prefix(2048))
            }
        }

        // Why: link text comes from the walker's own text, so a link is checked once without a second subtree walk
        mutating func closeLinkText(_ tag: String, element: Int?) {
            if let element, openLinks.last?.element == element {
                let link = openLinks.removeLast()
                if let warning = LinkAnalyzer.check(href: link.href, displayText: String(link.text.prefix(2048))) {
                    links.append(warning)
                }
            } else if Self.textBreakTags.contains(tag) {
                appendLinkText(" ")
            }
        }

        mutating func noteDecoratedClasses(_ items: [CSSItem]) {
            for item in items {
                switch item {
                case .style(let selector, let declarations):
                    guard declarations.contains(where: Self.paintsBox) else { continue }
                    for name in Self.subjectClasses(selector) { decoratedClasses.insert(name) }
                case .group(_, _, let inner):
                    noteDecoratedClasses(inner)
                case .keyframes:
                    continue
                }
            }
        }

        // Why: an empty block coloured or sized by a class rule is a visible bar, not blank space
        static func paintsBox(_ declaration: CSSDeclaration) -> Bool {
            let name = declaration.lowerName
            guard name.hasPrefix("background") || name == "height" || name == "min-height"
                || (name.hasPrefix("border") && name != "border-collapse" && name != "border-spacing") else { return false }
            let value = CSSSerializer.serialize(CSSWriter.flatten(declaration.value)).lowercased()
                .replacingOccurrences(of: "!important", with: "").filter { !$0.isWhitespace }
            return !["", "none", "transparent", "0", "0px", "auto", "initial", "inherit", "unset"].contains(value)
        }

        static func subjectClasses(_ selector: [CSSToken]) -> [String] {
            var result: [String] = []
            var compound: [String] = []
            var i = 0
            while i < selector.count {
                switch selector[i] {
                case .comma:
                    result += compound
                    compound = []
                case .whitespace, .delim(">"), .delim("+"), .delim("~"):
                    compound = []
                case .delim("."):
                    if i + 1 < selector.count, case .ident(let name) = selector[i + 1] {
                        let lower = name.lowercased()
                        if lower != "oh-body" { compound.append(lower) }
                        i += 1
                    }
                default:
                    break
                }
                i += 1
            }
            return result + compound
        }
    }

    struct Writer {
        let walker: Walker
        let transform: ColorTransform
        let colors: ColorContext?
        var bodyAttributes = ""
        var bodyClass = ""
        var bodyAttributeCSS = ""

        struct Context {
            var text: ThemeColor
            var background: ThemeColor
            var textUnknown = false
            var backgroundUnknown = false
        }

        init(walker: Walker, transform: ColorTransform, colors: ColorContext?) {
            self.walker = walker
            self.transform = transform
            self.colors = colors
        }

        mutating func write() -> String {
            var stack: [Context] = []
            if let colors { stack.append(Context(text: colors.text, background: colors.canvas)) }
            writeBody(&stack)
            var out = ""
            out.reserveCapacity(walker.textLength + walker.elements.count * 24)
            for op in walker.ops {
                switch op {
                case .text(let s):
                    appendEscapedText(s, to: &out)
                case .raw(let s):
                    out.append(s)
                case .close(let tag):
                    out.append("</")
                    out.append(tag)
                    out.append(">")
                    if colors != nil, stack.count > 1 { stack.removeLast() }
                case .open(let index):
                    let element = walker.elements[index]
                    var (attributes, style) = resolvedAttributes(element.attributes, style: element.style,
                                                                  link: element.tag == "a")
                    if colors != nil {
                        let context = derive(stack.last!, element: element, style: style, colorAttributes: element.attributes)
                        var next = context
                        if element.hasDirectText, !context.textUnknown, !context.backgroundUnknown {
                            let nudged = ColorRemapper.nudged(text: context.text, on: context.background)
                            if nudged != context.text {
                                style.removeAll { $0.lowerName == "color" }
                                style.append(CSSDeclaration(name: "color", value: [
                                    ColorTransform.component(nudged), .token(.whitespace), .token(.delim("!")),
                                    .token(.ident("important")),
                                ]))
                                if !attributes.contains(where: { $0.0 == "style" }) { attributes.append(("style", "")) }
                                next.text = nudged
                            }
                        }
                        if !HTMLSanitizer.voidTags.contains(element.tag) { stack.append(next) }
                    }
                    out.append("<")
                    out.append(element.tag)
                    for (key, value) in attributes {
                        if key == "style" {
                            let css = CSSSerializer.serialize(CSSWriter.tokens(style))
                            if !css.isEmpty { appendAttr("style", css, to: &out) }
                        } else if HTMLSanitizer.booleanAttributes.contains(key), value.isEmpty {
                            out.append(" ")
                            out.append(key)
                        } else {
                            appendAttr(key, value, to: &out)
                        }
                    }
                    out.append(">")
                }
            }
            return out
        }

        mutating func writeBody(_ stack: inout [Context]) {
            let (attributes, fromAttributes) = resolvedAttributes(walker.bodyAttributes, style: [])
            var attributeCSS = fromAttributes
            for (key, value) in attributes where key == "bgcolor" || key == "text" {
                guard case .color(let c) = CSSColor.parseLegacyAttribute(value) else { continue }
                attributeCSS.append(CSSDeclaration(name: key == "bgcolor" ? "background-color" : "color",
                                                   value: [ColorTransform.component(c)]))
            }
            if let url = walker.bodyBackground {
                attributeCSS.append(CSSDeclaration(name: "background-image", value: [.token(.url(url))]))
            }
            let style = transform.apply(walker.body)
            if colors != nil, let root = stack.last {
                stack[stack.count - 1] = apply(ColorTransform.ownColors(attributeCSS + style), to: root, isLink: false)
            }
            bodyAttributeCSS = attributeCSS.isEmpty ? "" : ".oh-body{" + CSSSerializer.serialize(CSSWriter.tokens(attributeCSS)) + "}"
            var out = ""
            for (key, value) in attributes {
                switch key {
                case "bgcolor", "text", "style": continue
                case "class": bodyClass = value
                default: appendAttr(key, value, to: &out)
                }
            }
            let css = CSSSerializer.serialize(CSSWriter.tokens(style))
            if !css.isEmpty { appendAttr("style", css, to: &out) }
            bodyAttributes = out
        }

        func resolvedAttributes(_ ops: [AttributeOp], style: [CSSDeclaration],
                                link: Bool = false) -> ([(String, String)], [CSSDeclaration]) {
            var attributes: [(String, String)] = []
            var pre: [CSSDeclaration] = []
            var hasStyle = false
            for op in ops {
                switch op {
                case .plain(let k, let v): attributes.append((k, v))
                case .style: attributes.append(("style", "")); hasStyle = true
                case .color(let k, let v):
                    switch transform.attribute(k, value: v) {
                    case .keep(let kept): attributes.append((k, kept))
                    case .drop: continue
                    case .style(let d): pre.append(d)
                    }
                }
            }
            if !pre.isEmpty, !hasStyle { attributes.append(("style", "")) }
            return (attributes, pre + transform.apply(style, link: link))
        }

        func derive(_ parent: Context, element: OpenElement, style: [CSSDeclaration], colorAttributes: [AttributeOp]) -> Context {
            var own = ColorTransform.ownColors(style)
            for case .color(let key, let raw) in colorAttributes {
                let value: CSSColorValue
                switch transform.attribute(key, value: raw) {
                case .keep(let kept): value = CSSColor.parseLegacyAttribute(kept)
                default: continue
                }
                if key == "bgcolor", own.background == nil { own.background = value }
                if key == "color", own.text == nil { own.text = value }
            }
            return apply(own, to: parent, isLink: element.isLink)
        }

        func apply(_ own: (text: CSSColorValue?, background: CSSColorValue?, image: Bool), to parent: Context,
                   isLink: Bool) -> Context {
            var c = parent
            if own.image { c.backgroundUnknown = true }
            switch own.background {
            case .color(let color)?:
                c.background = color.alpha < 1 ? color.composited(over: parent.background) : color
                if !own.image { c.backgroundUnknown = false }
            case .unknown?:
                c.backgroundUnknown = true
            default:
                break
            }
            switch own.text {
            case .color(let color)?:
                c.text = color
                c.textUnknown = color.alpha == 0
            case .unknown?:
                c.textUnknown = true
            case .transparent?:
                c.textUnknown = true
            default:
                if isLink, let colors {
                    c.text = colors.link
                    c.textUnknown = false
                }
            }
            return c
        }

        func appendAttr(_ key: String, _ value: String, to out: inout String) {
            out.append(" ")
            out.append(key)
            out.append("=\"")
            appendEscapedAttribute(value, to: &out)
            out.append("\"")
        }
    }
}

extension ColorTransform {
    static let identity = ColorTransform(mode: .none, dropColorScheme: false)

    init(mode: Mode, dropColorScheme: Bool) {
        self.mode = mode
        self.dropColorScheme = dropColorScheme
    }
}

func appendEscapedText(_ s: String, to out: inout String) {
    let utf8 = s.utf8
    var sliceStart = utf8.startIndex
    var i = sliceStart
    while i < utf8.endIndex {
        let replacement: String
        switch utf8[i] {
        case 38: replacement = "&amp;"
        case 60: replacement = "&lt;"
        case 62: replacement = "&gt;"
        case 0: replacement = ""
        default:
            utf8.formIndex(after: &i)
            continue
        }
        if sliceStart < i { out.append(contentsOf: s[sliceStart..<i]) }
        if !replacement.isEmpty { out.append(replacement) }
        utf8.formIndex(after: &i)
        sliceStart = i
    }
    if sliceStart == utf8.startIndex {
        out.append(s)
    } else if sliceStart < utf8.endIndex {
        out.append(contentsOf: s[sliceStart..<utf8.endIndex])
    }
}

func appendEscapedAttribute(_ s: String, to out: inout String) {
    let utf8 = s.utf8
    var sliceStart = utf8.startIndex
    var i = sliceStart
    while i < utf8.endIndex {
        let replacement: String
        switch utf8[i] {
        case 38: replacement = "&amp;"
        case 60: replacement = "&lt;"
        case 62: replacement = "&gt;"
        case 34: replacement = "&quot;"
        case 39: replacement = "&#39;"
        case 0: replacement = ""
        default:
            utf8.formIndex(after: &i)
            continue
        }
        if sliceStart < i { out.append(contentsOf: s[sliceStart..<i]) }
        if !replacement.isEmpty { out.append(replacement) }
        utf8.formIndex(after: &i)
        sliceStart = i
    }
    if sliceStart == utf8.startIndex {
        out.append(s)
    } else if sliceStart < utf8.endIndex {
        out.append(contentsOf: s[sliceStart..<utf8.endIndex])
    }
}

func escapeText(_ s: String) -> String {
    guard s.utf8.contains(where: { $0 == 38 || $0 == 60 || $0 == 62 || $0 == 0 }) else { return s }
    var out = ""
    out.reserveCapacity(s.utf8.count + 32)
    appendEscapedText(s, to: &out)
    return out
}

func escapeAttribute(_ s: String) -> String {
    guard s.utf8.contains(where: { $0 == 38 || $0 == 60 || $0 == 62 || $0 == 34 || $0 == 39 || $0 == 0 }) else { return s }
    var out = ""
    out.reserveCapacity(s.utf8.count + 32)
    appendEscapedAttribute(s, to: &out)
    return out
}
