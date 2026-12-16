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
    struct Flags: OptionSet {
        let rawValue: UInt32
        static let special = Flags(rawValue: 1 << 0)
        static let scope = Flags(rawValue: 1 << 1)
        static let formatter = Flags(rawValue: 1 << 2)
        static let adoption = Flags(rawValue: 1 << 3)
        static let closesP = Flags(rawValue: 1 << 4)
        static let heading = Flags(rawValue: 1 << 5)
        static let applet = Flags(rawValue: 1 << 6)
        static let voidReopens = Flags(rawValue: 1 << 7)
        static let void = Flags(rawValue: 1 << 8)
        static let endCloser = Flags(rawValue: 1 << 9)
        static let dropped = Flags(rawValue: 1 << 10)
        static let section = Flags(rawValue: 1 << 11)
        static let rcdata = Flags(rawValue: 1 << 12)
        static let rawtext = Flags(rawValue: 1 << 13)
        static let liBreaker = Flags(rawValue: 1 << 14)
        static let tableRows = Flags(rawValue: 1 << 15)
    }

    enum T {
        static let a: Int32 = 0, b: Int32 = 1, body: Int32 = 2, html: Int32 = 3, head: Int32 = 4, p: Int32 = 5
        static let li: Int32 = 6, dd: Int32 = 7, dt: Int32 = 8, table: Int32 = 9, tbody: Int32 = 10, thead: Int32 = 11
        static let tfoot: Int32 = 12, tr: Int32 = 13, td: Int32 = 14, th: Int32 = 15, caption: Int32 = 16
        static let colgroup: Int32 = 17, col: Int32 = 18, select: Int32 = 19, option: Int32 = 20, optgroup: Int32 = 21
        static let form: Int32 = 22, ruby: Int32 = 23, rp: Int32 = 24, rt: Int32 = 25, br: Int32 = 26
        static let input: Int32 = 27, keygen: Int32 = 28, textarea: Int32 = 29, script: Int32 = 30, style: Int32 = 31
        static let noscript: Int32 = 32, frameset: Int32 = 33, frame: Int32 = 34, noframes: Int32 = 35, title: Int32 = 36
        static let plaintext: Int32 = 37, xmp: Int32 = 38, button: Int32 = 39, ol: Int32 = 40, ul: Int32 = 41
        static let base: Int32 = 42, basefont: Int32 = 43, bgsound: Int32 = 44, command: Int32 = 45, link: Int32 = 46
        static let meta: Int32 = 47
    }

    // Why: SwiftSoup 2.14.1 tag sets (HtmlTreeBuilder.TagSets and HtmlTreeBuilderState.Constants), not the WHATWG ones
    private static let table: (ids: [String: Int32], flags: [Flags]) = {
        var ids: [String: Int32] = [:]
        var flags: [Flags] = []
        let fixed = ["a", "b", "body", "html", "head", "p", "li", "dd", "dt", "table", "tbody", "thead", "tfoot", "tr",
                     "td", "th", "caption", "colgroup", "col", "select", "option", "optgroup", "form", "ruby", "rp", "rt",
                     "br", "input", "keygen", "textarea", "script", "style", "noscript", "frameset", "frame", "noframes",
                     "title", "plaintext", "xmp", "button", "ol", "ul", "base", "basefont", "bgsound", "command", "link",
                     "meta"]
        func id(_ name: String) -> Int {
            if let id = ids[name] { return Int(id) }
            ids[name] = Int32(flags.count)
            flags.append([])
            return flags.count - 1
        }
        for name in fixed { _ = id(name) }
        func add(_ flag: Flags, _ names: [String]) { for name in names { flags[id(name)].insert(flag) } }
        add(.special, ["address", "applet", "area", "article", "aside", "base", "basefont", "bgsound", "blockquote", "body",
                       "br", "button", "caption", "center", "col", "colgroup", "command", "dd", "details", "dir", "div", "dl",
                       "dt", "embed", "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2",
                       "h3", "h4", "h5", "h6", "head", "header", "hgroup", "hr", "html", "iframe", "img", "input", "isindex",
                       "li", "link", "listing", "marquee", "menu", "meta", "nav", "noembed", "noframes", "noscript", "object",
                       "ol", "p", "param", "plaintext", "pre", "script", "section", "select", "style", "summary", "table",
                       "tbody", "td", "textarea", "tfoot", "th", "thead", "title", "tr", "ul", "wbr", "xmp"])
        add(.scope, ["applet", "caption", "html", "table", "td", "th", "marquee", "object"])
        add(.formatter, ["b", "big", "code", "em", "font", "i", "s", "small", "strike", "strong", "tt", "u"])
        add(.adoption, ["a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt", "u"])
        add(.closesP, ["address", "article", "aside", "blockquote", "center", "details", "dir", "div", "dl", "fieldset",
                       "figcaption", "figure", "footer", "header", "hgroup", "menu", "nav", "ol", "p", "section", "summary",
                       "ul", "h1", "h2", "h3", "h4", "h5", "h6", "pre", "listing"])
        add(.heading, ["h1", "h2", "h3", "h4", "h5", "h6"])
        add(.applet, ["applet", "marquee", "object"])
        add(.voidReopens, ["area", "br", "hr", "img", "keygen", "wbr", "input"])
        add(.void, ["area", "br", "hr", "img", "keygen", "wbr", "input", "embed", "param", "source", "track", "base",
                    "basefont", "bgsound", "command", "link", "meta", "col", "frame"])
        add(.endCloser, ["address", "article", "aside", "blockquote", "button", "center", "details", "dir", "div", "dl",
                         "fieldset", "figcaption", "figure", "footer", "header", "hgroup", "listing", "menu", "nav", "ol",
                         "pre", "section", "summary", "ul", "dd", "dt"])
        add(.dropped, ["caption", "col", "colgroup", "frame", "head", "tbody", "td", "tfoot", "th", "thead", "tr"])
        add(.section, ["tbody", "thead", "tfoot"])
        add(.rcdata, ["title", "textarea"])
        add(.rawtext, ["style", "xmp", "iframe", "noembed", "noframes"])
        add(.liBreaker, ["address", "div", "p"])
        add(.tableRows, ["caption", "col", "colgroup", "tbody", "td", "tfoot", "th", "thead", "tr"])
        return (ids, flags)
    }()

    enum Raw { case none, rcdata, rawtext, script, plaintext }

    enum Token {
        case start(Int32, key: Int, selfClosing: Bool, hidden: Bool)
        case end(Int32)
        case text(nonSpace: Bool)
    }

    // Why: replays SwiftSoup's tree builder on tag names only, so depth tracks the tree the sanitizer will parse
    struct Model {
        enum Mode { case beforeHead, inHead, inHeadNoscript, afterHead, inBody, inTable, inCaption, inColumnGroup
            case inTableBody, inRow, inCell, inSelect, inFrameset, afterFrameset }
        struct Entry {
            var tag: Int32
            var uid: Int
            var phantom: Bool
        }
        // Why: adjacent markers are stored as one entry with a count, so markers left behind by popped tables cannot
        // grow the list without bound
        struct Active {
            var uid: Int
            var tag: Int32
            var key: Int
            var markers = 0
            var isMarker: Bool { uid < 0 }
        }

        let flags: [Flags]
        var mode = Mode.beforeHead
        // Why: phantom entries left the parser's stack but stay ancestors in the tree, so they count but never match
        private(set) var stack: [Entry] = []
        private(set) var active: [Active] = []
        private var live = Set<Int>()
        // Why: kept in step with every change to active and live, so the limiter never rescans the list per tag
        private var activeUIDs = Set<Int>()
        private(set) var activeCount = 0
        private var liveActive = 0
        private var nextUID = 0
        private var formUID: Int?
        private var formOpen = false
        private(set) var tables = 0
        var raw = Raw.none
        private var closeAfter: Int32?

        init(flags: [Flags]) { self.flags = flags }

        var depth: Int { stack.count }
        var pending: Int { activeCount - liveActive }
        var beforeBody: Bool { mode == .beforeHead || mode == .inHead || mode == .afterHead }
        var inTableMode: Bool {
            switch mode {
            case .inTable, .inTableBody, .inRow, .inColumnGroup: return true
            default: return false
            }
        }

        private func has(_ tag: Int32, _ flag: Flags) -> Bool { tag >= 0 && Int(tag) < flags.count && flags[Int(tag)].contains(flag) }
        private var top: Int? { stack.lastIndex { !$0.phantom } }
        private var current: Int32 { top.map { stack[$0].tag } ?? T.body }

        private func lastIndex(_ tag: Int32) -> Int? { stack.lastIndex { !$0.phantom && $0.tag == tag } }
        private func below(_ index: Int) -> Int? { stack[..<index].lastIndex { !$0.phantom } }

        private func inScope(_ match: (Int32) -> Bool, extra: (Int32) -> Bool = { _ in false }) -> Bool {
            for entry in stack.reversed() where !entry.phantom {
                if match(entry.tag) { return true }
                if has(entry.tag, .scope) || extra(entry.tag) { return false }
            }
            return false
        }
        private func inScope(_ tag: Int32) -> Bool { inScope { $0 == tag } }
        private func inButtonScope(_ tag: Int32) -> Bool { inScope({ $0 == tag }, extra: { $0 == T.button }) }
        private func inListScope(_ tag: Int32) -> Bool { inScope({ $0 == tag }, extra: { $0 == T.ol || $0 == T.ul }) }
        private func inTableScope(_ tag: Int32) -> Bool {
            for entry in stack.reversed() where !entry.phantom {
                if entry.tag == tag { return true }
                if entry.tag == T.table { return false }
            }
            return false
        }
        private func inSelectScope(_ tag: Int32) -> Bool {
            for entry in stack.reversed() where !entry.phantom {
                if entry.tag == tag { return true }
                if entry.tag != T.option && entry.tag != T.optgroup { return false }
            }
            return false
        }

        private mutating func trim() {
            while let last = stack.last, last.phantom { stack.removeLast() }
        }

        private mutating func pop(to index: Int) {
            guard index >= 0, index < stack.count else { return }
            for entry in stack[index...] where !entry.phantom {
                makeDead(entry.uid)
                if entry.tag == T.table { tables -= 1 }
            }
            stack.removeSubrange(index...)
            trim()
        }
        private mutating func popTop() { if let top { pop(to: top) } }
        private mutating func popToClose(_ tag: Int32) { if let index = lastIndex(tag) { pop(to: index) } }
        private mutating func popToClose(_ match: (Int32) -> Bool) {
            if let index = stack.lastIndex(where: { !$0.phantom && match($0.tag) }) { pop(to: index) }
        }

        private mutating func remove(uid: Int, keepDepth: Bool) {
            guard let index = stack.lastIndex(where: { !$0.phantom && $0.uid == uid }) else { return }
            makeDead(uid)
            if stack[index].tag == T.table { tables -= 1 }
            if keepDepth {
                stack[index].phantom = true
            } else {
                stack.remove(at: index)
            }
            trim()
        }

        private mutating func clear(_ match: (Int32) -> Bool) {
            if let index = stack.lastIndex(where: { !$0.phantom && match($0.tag) }) {
                if index + 1 < stack.count { pop(to: index + 1) }
            } else {
                pop(to: 0)
            }
        }

        @discardableResult
        private mutating func insert(_ tag: Int32, selfClosing: Bool = false) -> Int {
            let uid = nextUID
            nextUID += 1
            stack.append(Entry(tag: tag, uid: uid, phantom: false))
            makeLive(uid)
            if tag == T.table { tables += 1 }
            if selfClosing { closeAfter = tag }
            return uid
        }

        private func activeIndex(_ tag: Int32) -> Int? {
            for index in active.indices.reversed() {
                if active[index].isMarker { return nil }
                if active[index].tag == tag { return index }
            }
            return nil
        }
        private func activeIndex(uid: Int) -> Int? {
            guard activeUIDs.contains(uid) else { return nil }
            return active.lastIndex { $0.uid == uid }
        }
        private mutating func removeActive(uid: Int) { if let index = activeIndex(uid: uid) { removeActive(at: index) } }

        private mutating func makeLive(_ uid: Int) {
            if live.insert(uid).inserted, activeUIDs.contains(uid) { liveActive += 1 }
        }
        private mutating func makeDead(_ uid: Int) {
            if live.remove(uid) != nil, activeUIDs.contains(uid) { liveActive -= 1 }
        }
        private mutating func track(_ item: Active, _ sign: Int) {
            guard !item.isMarker else { return }
            if sign > 0 { activeUIDs.insert(item.uid) } else { activeUIDs.remove(item.uid) }
            activeCount += sign
            if live.contains(item.uid) { liveActive += sign }
        }
        private mutating func appendActive(_ item: Active) {
            track(item, 1)
            active.append(item)
        }
        private mutating func pushMarker() {
            if let last = active.last, last.isMarker {
                active[active.count - 1].markers += 1
            } else {
                active.append(Active(uid: -1, tag: -1, key: -1, markers: 1))
            }
        }
        private mutating func removeActive(at index: Int) {
            track(active[index], -1)
            active.remove(at: index)
            if index > 0, index < active.count, active[index - 1].isMarker, active[index].isMarker {
                active[index - 1].markers += active[index].markers
                active.remove(at: index)
            }
        }
        private mutating func setActiveUID(_ index: Int, _ uid: Int) {
            track(active[index], -1)
            active[index].uid = uid
            track(active[index], 1)
        }
        private mutating func clearToMarker() {
            while let last = active.last {
                if last.isMarker {
                    if last.markers > 1 { active[active.count - 1].markers -= 1 } else { active.removeLast() }
                    return
                }
                removeActive(at: active.count - 1)
            }
        }

        // Why: SwiftSoup drops the earliest of three equal entries; an unknown key makes that outcome unknowable
        func reopenIsAmbiguous(_ tag: Int32, key: Int) -> Bool {
            var same = 0
            var unknown = key < 0
            for item in active.reversed() {
                if item.isMarker { break }
                if item.tag == tag {
                    same += 1
                    if item.key < 0 { unknown = true }
                }
            }
            return unknown && same >= 3
        }

        private mutating func pushActive(_ uid: Int, _ tag: Int32, key: Int) {
            var seen = 0
            for index in active.indices.reversed() {
                if active[index].isMarker { break }
                if active[index].tag == tag && active[index].key == key && key >= 0 { seen += 1 }
                if seen == 3 {
                    removeActive(at: index)
                    break
                }
            }
            appendActive(Active(uid: uid, tag: tag, key: key))
        }

        private mutating func reconstruct() {
            guard let last = active.last, !last.isMarker, !live.contains(last.uid) else { return }
            var position = active.count - 1
            while position > 0 {
                let entry = active[position - 1]
                if entry.isMarker || live.contains(entry.uid) { break }
                position -= 1
            }
            for index in position..<active.count {
                setActiveUID(index, insert(active[index].tag))
            }
        }

        mutating func process(_ token: Token) {
            closeAfter = nil
            dispatch(token)
            if let tag = closeAfter {
                closeAfter = nil
                dispatch(.end(tag))
            }
        }

        @discardableResult
        private mutating func dispatch(_ token: Token) -> Bool {
            switch mode {
            case .beforeHead: return beforeHead(token)
            case .inHead: return inHead(token)
            case .inHeadNoscript: return inHeadNoscript(token)
            case .afterHead: return afterHead(token)
            case .inBody: return inBody(token)
            case .inTable: return inTable(token)
            case .inCaption: return inCaption(token)
            case .inColumnGroup: return inColumnGroup(token)
            case .inTableBody: return inTableBody(token)
            case .inRow: return inRow(token)
            case .inCell: return inCell(token)
            case .inSelect: return inSelect(token)
            case .inFrameset, .afterFrameset: return inFrameset(token)
            }
        }
        @discardableResult
        private mutating func start(_ tag: Int32) -> Bool { dispatch(.start(tag, key: 0, selfClosing: false, hidden: false)) }
        @discardableResult
        private mutating func end(_ tag: Int32) -> Bool { dispatch(.end(tag)) }

        private mutating func headElement(_ tag: Int32, selfClosing: Bool) {
            if selfClosing { return }
            if tag == T.title { raw = .rcdata }
            if tag == T.style || tag == T.noframes { raw = .rawtext }
            if tag == T.script { raw = .script }
        }
        private func isHeadElement(_ tag: Int32) -> Bool {
            tag == T.base || tag == T.basefont || tag == T.bgsound || tag == T.command || tag == T.link || tag == T.meta
                || tag == T.title || tag == T.style || tag == T.noframes || tag == T.script
        }

        private mutating func beforeHead(_ token: Token) -> Bool {
            switch token {
            case .text(let nonSpace):
                if nonSpace {
                    mode = .inBody
                    return dispatch(token)
                }
            case .start(let tag, _, _, _):
                if tag == T.html { return true }
                mode = .inHead
                if tag == T.head { return true }
                return dispatch(token)
            case .end(let tag):
                if tag == T.head || tag == T.body || tag == T.html || tag == T.br {
                    mode = .inHead
                    return dispatch(token)
                }
            }
            return true
        }

        private mutating func inHead(_ token: Token) -> Bool {
            switch token {
            case .text(let nonSpace):
                if nonSpace {
                    mode = .inBody
                    return dispatch(token)
                }
            case .start(let tag, _, let selfClosing, _):
                if tag == T.html || tag == T.head { return true }
                if isHeadElement(tag) {
                    headElement(tag, selfClosing: selfClosing)
                } else if tag == T.noscript {
                    if !selfClosing { mode = .inHeadNoscript }
                } else {
                    mode = .afterHead
                    return dispatch(token)
                }
            case .end(let tag):
                if tag == T.head {
                    mode = .afterHead
                } else if tag == T.body || tag == T.html || tag == T.br {
                    mode = .afterHead
                    return dispatch(token)
                }
            }
            return true
        }

        private mutating func inHeadNoscript(_ token: Token) -> Bool {
            switch token {
            case .text: break
            case .start(let tag, _, let selfClosing, _):
                if tag == T.style || tag == T.noframes { headElement(tag, selfClosing: selfClosing) }
            case .end(let tag):
                if tag == T.noscript { mode = .inHead }
            }
            return true
        }

        private mutating func afterHead(_ token: Token) -> Bool {
            switch token {
            case .text(let nonSpace):
                if nonSpace {
                    mode = .inBody
                    return dispatch(token)
                }
            case .start(let tag, _, let selfClosing, _):
                if tag == T.html || tag == T.head { return true }
                if tag == T.body {
                    mode = .inBody
                } else if tag == T.frameset {
                    insert(tag, selfClosing: selfClosing)
                    mode = .inFrameset
                } else if isHeadElement(tag) && tag != T.command {
                    headElement(tag, selfClosing: selfClosing)
                } else {
                    mode = .inBody
                    return dispatch(token)
                }
            case .end(let tag):
                if tag == T.body || tag == T.html {
                    mode = .inBody
                    return dispatch(token)
                }
            }
            return true
        }

        private mutating func closeP() {
            if inButtonScope(T.p) { end(T.p) }
        }

        private mutating func inBody(_ token: Token) -> Bool {
            switch token {
            case .text(let nonSpace):
                _ = nonSpace
                reconstruct()
                return true
            case .start(let tag, let key, let selfClosing, _):
                return inBodyStart(tag, key: key, selfClosing: selfClosing)
            case .end(let tag):
                return inBodyEnd(tag)
            }
        }

        private mutating func inBodyStart(_ tag: Int32, key: Int, selfClosing: Bool) -> Bool {
            if tag == T.a {
                if activeIndex(T.a) != nil {
                    end(T.a)
                    if let remaining = lastIndex(T.a) {
                        let uid = stack[remaining].uid
                        removeActive(uid: uid)
                        remove(uid: uid, keepDepth: true)
                    }
                }
                reconstruct()
                let uid = insert(tag, selfClosing: selfClosing)
                pushActive(uid, tag, key: key)
            } else if has(tag, .formatter) {
                reconstruct()
                let uid = insert(tag, selfClosing: selfClosing)
                pushActive(uid, tag, key: key)
            } else if tag == T.li || tag == T.dd || tag == T.dt {
                let matches: (Int32) -> Bool = tag == T.li ? { $0 == T.li } : { $0 == T.dd || $0 == T.dt }
                for entry in stack.reversed() where !entry.phantom {
                    if matches(entry.tag) {
                        end(entry.tag)
                        break
                    }
                    if has(entry.tag, .special) && !has(entry.tag, .liBreaker) { break }
                }
                closeP()
                insert(tag, selfClosing: selfClosing)
            } else if has(tag, .heading) {
                // Why: SwiftSoup reads the current element before closing the paragraph
                let before = current
                closeP()
                if has(before, .heading), top != nil { popTop() }
                insert(tag, selfClosing: selfClosing)
            } else if has(tag, .closesP) {
                closeP()
                insert(tag, selfClosing: selfClosing)
            } else if has(tag, .applet) {
                reconstruct()
                insert(tag, selfClosing: selfClosing)
                pushMarker()
            } else if has(tag, .voidReopens) {
                reconstruct()
            } else if tag == T.rp || tag == T.rt {
                if inScope(T.ruby) {
                    if current != T.ruby, let ruby = lastIndex(T.ruby), ruby + 1 < stack.count { pop(to: ruby + 1) }
                    insert(tag, selfClosing: selfClosing)
                }
            } else if tag == T.table {
                closeP()
                insert(tag, selfClosing: selfClosing)
                mode = .inTable
            } else if tag == T.form {
                if formOpen { return false }
                closeP()
                formUID = insert(tag)
                formOpen = true
            } else if tag == T.html || tag == T.body || has(tag, .dropped) || has(tag, .void) {
                return true
            } else if isHeadElement(tag) {
                headElement(tag, selfClosing: selfClosing)
            } else if tag == T.textarea || has(tag, .rawtext) {
                if tag == T.xmp {
                    closeP()
                    reconstruct()
                }
                if !selfClosing { raw = tag == T.textarea ? .rcdata : .rawtext }
            } else if tag == T.select {
                reconstruct()
                insert(tag, selfClosing: selfClosing)
                mode = .inSelect
            } else if tag == T.plaintext {
                reconstruct()
                insert(tag, selfClosing: selfClosing)
                raw = .plaintext
            } else if tag == T.option || tag == T.optgroup {
                if current == T.option { end(T.option) }
                reconstruct()
                insert(tag, selfClosing: selfClosing)
            } else {
                reconstruct()
                insert(tag, selfClosing: selfClosing)
            }
            return true
        }

        private mutating func anyOtherEnd(_ tag: Int32) -> Bool {
            for index in stack.indices.reversed() where !stack[index].phantom {
                let entry = stack[index]
                if entry.tag == tag {
                    if has(tag, .adoption) { removeActive(uid: entry.uid) }
                    pop(to: index)
                    return true
                }
                if has(entry.tag, .special) { return false }
            }
            return false
        }

        private mutating func inBodyEnd(_ tag: Int32) -> Bool {
            if has(tag, .adoption) { return adopt(tag) }
            if has(tag, .endCloser) {
                guard inScope(tag) else { return false }
                popToClose(tag)
            } else if tag == T.li {
                guard inListScope(T.li) else { return false }
                popToClose(T.li)
            } else if tag == T.body || tag == T.html {
                return inScope(T.body)
            } else if tag == T.form {
                let uid = formUID
                let wasOpen = formOpen
                formOpen = false
                formUID = nil
                guard wasOpen, inScope(T.form) else { return false }
                if let uid { remove(uid: uid, keepDepth: true) }
            } else if tag == T.p {
                if inButtonScope(T.p) { popToClose(T.p) }
            } else if has(tag, .heading) {
                let flags = self.flags
                let heading: (Int32) -> Bool = { $0 >= 0 && Int($0) < flags.count && flags[Int($0)].contains(.heading) }
                guard inScope(heading) else { return false }
                popToClose(heading)
            } else if has(tag, .applet) {
                guard inScope(tag) else { return false }
                popToClose(tag)
                clearToMarker()
            } else if tag == T.br {
                start(T.br)
                return false
            } else {
                return anyOtherEnd(tag)
            }
            return true
        }

        // Why: the adoption agency, including SwiftSoup's 64-entry furthest-block window and its stalled inner loop
        private mutating func adopt(_ tag: Int32) -> Bool {
            for _ in 0..<8 {
                guard let formatIndex = activeIndex(tag) else { return anyOtherEnd(tag) }
                let format = active[formatIndex]
                guard live.contains(format.uid) else {
                    removeActive(at: formatIndex)
                    return anyOtherEnd(tag)
                }
                guard inScope(tag) else { return false }
                var parserIndex = 2
                var seen = false
                var furthest: Int?
                for index in stack.indices where !stack[index].phantom {
                    if parserIndex >= 64 { break }
                    if stack[index].uid == format.uid {
                        seen = true
                    } else if seen && has(stack[index].tag, .special) {
                        furthest = stack[index].uid
                        break
                    }
                    parserIndex += 1
                }
                guard let furthestUID = furthest else {
                    popToClose(tag)
                    removeActive(uid: format.uid)
                    return true
                }
                var node = furthestUID
                for _ in 0..<3 {
                    if let index = stack.lastIndex(where: { !$0.phantom && $0.uid == node }) {
                        guard let above = below(index) else { break }
                        node = stack[above].uid
                    }
                    guard let activeAt = activeIndex(uid: node) else {
                        remove(uid: node, keepDepth: false)
                        continue
                    }
                    if node == format.uid { break }
                    let clone = nextUID
                    nextUID += 1
                    setActiveUID(activeAt, clone)
                    if let index = stack.lastIndex(where: { !$0.phantom && $0.uid == node }) {
                        stack[index].uid = clone
                        makeDead(node)
                        makeLive(clone)
                    }
                    node = clone
                }
                removeActive(uid: format.uid)
                remove(uid: format.uid, keepDepth: true)
                if let index = stack.lastIndex(where: { !$0.phantom && $0.uid == furthestUID }) {
                    let uid = nextUID
                    nextUID += 1
                    stack.insert(Entry(tag: tag, uid: uid, phantom: false), at: index + 1)
                    makeLive(uid)
                }
            }
            return true
        }

        private mutating func resetMode() {
            for entry in stack.reversed() where !entry.phantom {
                switch entry.tag {
                case T.select: mode = .inSelect
                case T.td, T.th: mode = .inCell
                case T.tr: mode = .inRow
                case T.tbody, T.thead, T.tfoot: mode = .inTableBody
                case T.caption: mode = .inCaption
                case T.colgroup: mode = .inColumnGroup
                case T.table: mode = .inTable
                case T.frameset: mode = .inFrameset
                default: continue
                }
                return
            }
            mode = .inBody
        }

        private mutating func inTable(_ token: Token) -> Bool {
            switch token {
            case .text(let nonSpace):
                if nonSpace { reconstruct() }
                return true
            case .start(let tag, _, let selfClosing, let hidden):
                switch tag {
                case T.caption:
                    clear { $0 == T.table }
                    pushMarker()
                    insert(tag, selfClosing: selfClosing)
                    mode = .inCaption
                case T.colgroup:
                    clear { $0 == T.table }
                    insert(tag, selfClosing: selfClosing)
                    mode = .inColumnGroup
                case T.col:
                    start(T.colgroup)
                    return dispatch(token)
                case T.tbody, T.thead, T.tfoot:
                    clear { $0 == T.table }
                    insert(tag, selfClosing: selfClosing)
                    mode = .inTableBody
                case T.td, T.th, T.tr:
                    start(T.tbody)
                    return dispatch(token)
                case T.table:
                    if end(T.table) { return dispatch(token) }
                case T.script, T.style:
                    headElement(tag, selfClosing: selfClosing)
                case T.input where hidden:
                    break
                case T.form:
                    if formOpen { return false }
                    formOpen = true
                    formUID = nil
                default:
                    return inBody(token)
                }
                return true
            case .end(let tag):
                switch tag {
                case T.table:
                    guard inTableScope(T.table) else { return false }
                    popToClose(T.table)
                    resetMode()
                    return true
                case T.body, T.caption, T.col, T.colgroup, T.html, T.tbody, T.td, T.tfoot, T.th, T.thead, T.tr:
                    return false
                default:
                    return inBody(token)
                }
            }
        }

        private mutating func inCaption(_ token: Token) -> Bool {
            switch token {
            case .end(T.caption):
                guard inTableScope(T.caption) else { return false }
                popToClose(T.caption)
                clearToMarker()
                mode = .inTable
                return true
            case .start(let tag, _, _, _) where has(tag, .tableRows):
                if end(T.caption) { return dispatch(token) }
                return true
            case .end(T.table):
                if end(T.caption) { return dispatch(token) }
                return true
            case .end(let tag) where tag == T.body || tag == T.html || (has(tag, .tableRows) && tag != T.caption):
                return false
            default:
                return inBody(token)
            }
        }

        private mutating func inColumnGroup(_ token: Token) -> Bool {
            switch token {
            case .text(nonSpace: false): return true
            case .start(T.html, _, _, _): return true
            case .start(T.col, _, _, _): return true
            case .end(T.colgroup):
                guard top != nil else { return false }
                popTop()
                mode = .inTable
                return true
            default:
                if end(T.colgroup) { return dispatch(token) }
                return true
            }
        }

        private mutating func exitSection(_ token: Token) -> Bool {
            guard inTableScope(T.tbody) || inTableScope(T.thead) || inScope(T.tfoot) else { return false }
            clear { $0 == T.tbody || $0 == T.thead || $0 == T.tfoot }
            end(current)
            return dispatch(token)
        }

        private mutating func inTableBody(_ token: Token) -> Bool {
            switch token {
            case .start(T.tr, _, let selfClosing, _):
                clear { $0 == T.tbody || $0 == T.thead || $0 == T.tfoot }
                insert(T.tr, selfClosing: selfClosing)
                mode = .inRow
                return true
            case .start(let tag, _, _, _) where tag == T.td || tag == T.th:
                start(T.tr)
                return dispatch(token)
            case .start(let tag, _, _, _) where has(tag, .section) || tag == T.caption || tag == T.col || tag == T.colgroup:
                return exitSection(token)
            case .end(let tag) where has(tag, .section):
                guard inTableScope(tag) else { return false }
                clear { $0 == T.tbody || $0 == T.thead || $0 == T.tfoot }
                popTop()
                mode = .inTable
                return true
            case .end(T.table):
                return exitSection(token)
            case .end(let tag) where tag == T.body || tag == T.caption || tag == T.col || tag == T.colgroup
                || tag == T.html || tag == T.td || tag == T.th || tag == T.tr:
                return false
            default:
                return inTable(token)
            }
        }

        private mutating func inRow(_ token: Token) -> Bool {
            switch token {
            case .start(let tag, _, let selfClosing, _) where tag == T.td || tag == T.th:
                clear { $0 == T.tr }
                insert(tag, selfClosing: selfClosing)
                mode = .inCell
                pushMarker()
                return true
            case .start(let tag, _, _, _) where has(tag, .tableRows):
                if end(T.tr) { return dispatch(token) }
                return false
            case .end(T.tr):
                guard inTableScope(T.tr) else { return false }
                clear { $0 == T.tr }
                popTop()
                mode = .inTableBody
                return true
            case .end(T.table):
                if end(T.tr) { return dispatch(token) }
                return false
            case .end(let tag) where tag == T.body || tag == T.caption || tag == T.col || tag == T.colgroup
                || tag == T.html || tag == T.td || tag == T.th:
                return false
            default:
                return inTable(token)
            }
        }

        private mutating func closeCell() {
            if inTableScope(T.td) { end(T.td) } else { end(T.th) }
        }

        private mutating func inCell(_ token: Token) -> Bool {
            switch token {
            case .end(let tag) where tag == T.td || tag == T.th:
                guard inTableScope(tag) else {
                    mode = .inRow
                    return false
                }
                popToClose(tag)
                clearToMarker()
                mode = .inRow
                return true
            case .end(let tag) where tag == T.body || tag == T.caption || tag == T.col || tag == T.colgroup || tag == T.html:
                return false
            case .end(let tag) where tag == T.table || has(tag, .section) || tag == T.tr:
                guard inTableScope(tag) else { return false }
                closeCell()
                return dispatch(token)
            case .start(let tag, _, _, _) where has(tag, .tableRows):
                guard inTableScope(T.td) || inTableScope(T.th) else { return false }
                closeCell()
                return dispatch(token)
            default:
                return inBody(token)
            }
        }

        private mutating func inSelect(_ token: Token) -> Bool {
            switch token {
            case .text: return true
            case .start(let tag, _, let selfClosing, _):
                switch tag {
                case T.option:
                    if current == T.option { end(T.option) }
                    insert(tag, selfClosing: selfClosing)
                case T.optgroup:
                    if current == T.option {
                        end(T.option)
                    } else if current == T.optgroup {
                        end(T.optgroup)
                    }
                    insert(tag, selfClosing: selfClosing)
                case T.select:
                    return end(T.select)
                case T.input, T.keygen, T.textarea:
                    guard inSelectScope(T.select) else { return false }
                    end(T.select)
                    return dispatch(token)
                case T.script:
                    headElement(tag, selfClosing: selfClosing)
                default:
                    return false
                }
                return true
            case .end(let tag):
                switch tag {
                case T.optgroup:
                    if current == T.option, let top, let under = below(top), stack[under].tag == T.optgroup { end(T.option) }
                    if current == T.optgroup { popTop() }
                case T.option:
                    if current == T.option { popTop() }
                case T.select:
                    guard inSelectScope(T.select) else { return false }
                    popToClose(T.select)
                    resetMode()
                default:
                    return false
                }
                return true
            }
        }

        private mutating func inFrameset(_ token: Token) -> Bool {
            switch token {
            case .start(T.frameset, _, let selfClosing, _) where mode == .inFrameset:
                insert(T.frameset, selfClosing: selfClosing)
            case .start(T.noframes, _, let selfClosing, _):
                headElement(T.noframes, selfClosing: selfClosing)
            case .end(T.frameset) where mode == .inFrameset:
                guard top != nil else { return false }
                popTop()
                if current != T.frameset { mode = .afterFrameset }
            default:
                return false
            }
            return true
        }
    }

    private static func withUTF8Bytes<R>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let result = string.utf8.withContiguousStorageIfAvailable(body) {
            return result
        }
        var copy = string
        return copy.withUTF8(body)
    }

    // Why: the parser recreates every open formatting element after each block, so their count multiplies element output
    static let maxReopened = 32

    static func limit(_ html: String, maxDepth: Int, maxTableDepth: Int) -> (html: String, changed: Bool) {
        withUTF8Bytes(html) { bytes in
            let n = bytes.count
            var removals: [Range<Int>] = []
            var framed = Set<Int>()
            var rcdataBroken = false
            var model = Model(flags: table.flags)
            var names = table.ids
            var keys: [String: Int] = [:]
            var suppressed: [Int32: Int] = [:]
            var textAny = false, textNonSpace = false, textNul = false
            var i = 0
            @inline(__always) func lower(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? b + 32 : b }
            @inline(__always) func isAlpha(_ b: UInt8) -> Bool { (b >= 65 && b <= 90) || (b >= 97 && b <= 122) }
            @inline(__always) func isSpace(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 10 || b == 12 || b == 13 }

            func flushText() {
                // Why: before the body a NUL is ordinary text that opens the body; inside it the parser drops it
                if textNul, model.beforeBody {
                    textAny = true
                    textNonSpace = true
                }
                textNul = false
                guard textAny else { return }
                model.process(.text(nonSpace: textNonSpace))
                textAny = false
                textNonSpace = false
            }
            func intern(_ name: [UInt8]) -> Int32 {
                let string = String(decoding: name, as: UTF8.self)
                if let id = names[string] { return id }
                let id = Int32(names.count)
                names[string] = id
                return id
            }

            // Why: a character reference can decode to whitespace, which a table treats differently from text
            func referenceIsSpace(_ start: Int) -> (end: Int, space: Bool) {
                var j = start + 1
                guard j < n else { return (j, false) }
                if bytes[j] == 35 {
                    j += 1
                    var hex = false
                    if j < n, bytes[j] == 120 || bytes[j] == 88 { hex = true; j += 1 }
                    var value = 0, digits = 0
                    while j < n {
                        let b = bytes[j]
                        let digit: Int
                        if b >= 48 && b <= 57 { digit = Int(b - 48) }
                        else if hex, b >= 97 && b <= 102 { digit = Int(b - 87) }
                        else if hex, b >= 65 && b <= 70 { digit = Int(b - 55) }
                        else { break }
                        value = min(value * (hex ? 16 : 10) + digit, 0x110000)
                        digits += 1
                        j += 1
                    }
                    guard digits > 0 else { return (start + 1, false) }
                    if j < n, bytes[j] == 59 { j += 1 }
                    return (j, value == 9 || value == 10 || value == 12 || value == 13 || value == 32)
                }
                for name in ["Tab;", "NewLine;"] where j + name.utf8.count <= n {
                    if zip(name.utf8, bytes[j..<(j + name.utf8.count)]).allSatisfy({ $0 == $1 }) {
                        return (j + name.utf8.count, true)
                    }
                }
                return (start + 1, false)
            }

            func scanText(_ start: Int, _ end: Int) {
                var j = start
                while j < end {
                    let b = bytes[j]
                    if b == 0 {
                        textNul = true
                        j += 1
                        continue
                    }
                    textAny = true
                    if b == 38 {
                        let (next, space) = referenceIsSpace(j)
                        if !space { textNonSpace = true }
                        j = min(next, end)
                        continue
                    }
                    if !isSpace(b) { textNonSpace = true }
                    j += 1
                }
            }

            struct Tag {
                var end: Int
                var name: [UInt8]
                var selfClosing = false
                var attributes: [(name: [UInt8], value: [UInt8]?, unsure: Bool, entity: Bool)] = []
            }

            // Why: follows SwiftSoup's tokenizer so the tag boundaries and self-closing flags match what it emits
            func readTag(_ nameStart: Int) -> Tag? {
                var j = nameStart
                var name: [UInt8] = []
                while j < n {
                    let b = bytes[j]
                    if isSpace(b) || b == 47 || b == 62 { break }
                    if b == 0 {
                        name.append(contentsOf: [0xEF, 0xBF, 0xBD])
                    } else {
                        name.append(lower(b))
                    }
                    j += 1
                }
                guard j < n else { return nil }
                var tag = Tag(end: 0, name: name)
                var k = j
                while k < n, isSpace(bytes[k]) { k += 1 }
                if k < n, bytes[k] == 62 {
                    tag.end = k + 1
                    return tag
                }
                if k < n, bytes[k] == 47 {
                    var m = k + 1
                    while m < n, isSpace(bytes[m]) { m += 1 }
                    if m < n, bytes[m] == 62 {
                        tag.selfClosing = true
                        tag.end = m + 1
                        return tag
                    }
                }
                enum State { case beforeName, name, afterName, beforeValue, quoted(UInt8), unquoted, afterQuoted, selfClosing }
                var state = State.beforeName
                var attrName: [UInt8] = []
                var attrValue: [UInt8] = []
                var unsure = false
                var entity = false
                var hasValue = false
                func finish() {
                    if !attrName.isEmpty || hasValue {
                        tag.attributes.append((attrName, hasValue ? attrValue : nil, unsure, entity))
                    }
                    attrName = []
                    attrValue = []
                    unsure = false
                    entity = false
                    hasValue = false
                }
                while j < n {
                    let b = bytes[j]
                    switch state {
                    case .beforeName:
                        if isSpace(b) { break }
                        if b == 47 { state = .selfClosing; break }
                        if b == 62 { tag.end = j + 1; return tag }
                        if b == 0 || b >= 128 { unsure = true }
                        attrName.append(lower(b))
                        state = .name
                    case .name:
                        if isSpace(b) { state = .afterName; break }
                        if b == 47 { finish(); state = .selfClosing; break }
                        if b == 61 { state = .beforeValue; break }
                        if b == 62 { finish(); tag.end = j + 1; return tag }
                        if b == 0 || b >= 128 { unsure = true }
                        attrName.append(lower(b))
                    case .afterName:
                        if isSpace(b) { break }
                        if b == 47 { finish(); state = .selfClosing; break }
                        if b == 61 { state = .beforeValue; break }
                        if b == 62 { finish(); tag.end = j + 1; return tag }
                        finish()
                        if b == 0 || b >= 128 { unsure = true }
                        attrName.append(lower(b))
                        state = .name
                    case .beforeValue:
                        if isSpace(b) { break }
                        hasValue = true
                        if b == 34 || b == 39 { state = .quoted(b); break }
                        if b == 62 { finish(); tag.end = j + 1; return tag }
                        if b == 0 || b == 13 { unsure = true }
                        if b == 38 { entity = true }
                        attrValue.append(b)
                        state = .unquoted
                    case .quoted(let quote):
                        if b == quote { finish(); state = .afterQuoted; break }
                        if b == 0 || b == 13 { unsure = true }
                        if b == 38 { entity = true }
                        attrValue.append(b)
                    case .unquoted:
                        if isSpace(b) { finish(); state = .beforeName; break }
                        if b == 62 { finish(); tag.end = j + 1; return tag }
                        if b == 0 || b == 13 { unsure = true }
                        if b == 38 { entity = true }
                        attrValue.append(b)
                    case .afterQuoted:
                        if isSpace(b) { state = .beforeName; break }
                        if b == 47 { state = .selfClosing; break }
                        if b == 62 { tag.end = j + 1; return tag }
                        state = .beforeName
                        continue
                    case .selfClosing:
                        if b == 62 { tag.selfClosing = true; tag.end = j + 1; return tag }
                        state = .beforeName
                        continue
                    }
                    j += 1
                }
                return nil
            }

            // Why: decodes only references whose meaning is certain; anything else leaves the key unknown
            func decoded(_ value: [UInt8]) -> [UInt8]? {
                var out: [UInt8] = []
                var j = 0
                while j < value.count {
                    guard value[j] == 38 else {
                        out.append(value[j])
                        j += 1
                        continue
                    }
                    guard let semicolon = value[j...].firstIndex(of: 59), semicolon - j <= 9 else { return nil }
                    let body = value[(j + 1)..<semicolon]
                    switch String(decoding: body, as: UTF8.self) {
                    case "amp": out.append(38)
                    case "lt": out.append(60)
                    case "gt": out.append(62)
                    case "quot": out.append(34)
                    default:
                        guard body.first == 35 else { return nil }
                        let digits = body.dropFirst()
                        let hex = digits.first == 120 || digits.first == 88
                        guard let text = String(bytes: hex ? digits.dropFirst() : digits, encoding: .ascii), !text.isEmpty,
                              text.allSatisfy({ $0.isHexDigit && (hex || $0.isNumber) }),
                              let code = UInt8(text, radix: hex ? 16 : 10), code >= 32, code < 127 else { return nil }
                        out.append(code)
                    }
                    j = semicolon + 1
                }
                return out
            }

            func key(_ tag: Tag) -> Int {
                var seen = Set<[UInt8]>()
                var parts: [UInt8] = []
                for attribute in tag.attributes where seen.insert(attribute.name).inserted {
                    // Why: SwiftSoup gives an attribute without a value the empty value when it compares formatting elements
                    guard !attribute.unsure else { return -1 }
                    var value = attribute.value ?? []
                    if attribute.entity {
                        guard let plain = decoded(value) else { return -1 }
                        value = plain
                    }
                    parts.append(contentsOf: attribute.name)
                    parts.append(0)
                    parts.append(contentsOf: value)
                    parts.append(0)
                }
                let string = String(decoding: parts, as: UTF8.self)
                if let id = keys[string] { return id }
                keys[string] = keys.count
                return keys.count - 1
            }

            func hiddenInput(_ tag: Tag) -> Bool? {
                guard let type = tag.attributes.first(where: { $0.name == Array("type".utf8) }) else { return false }
                if type.unsure || type.entity { return nil }
                return type.value.map { $0.map(lower) == Array("hidden".utf8) } ?? false
            }

            func skipUntil(_ start: Int, _ byte: UInt8) -> Int {
                var j = start
                while j < n, bytes[j] != byte { j += 1 }
                return min(n, j + 1)
            }

            func skipComment(_ start: Int) -> Int {
                enum State { case start, startDash, comment, endDash, end, bang }
                var state = State.start
                var j = start
                while j < n {
                    let b = bytes[j]
                    switch state {
                    case .start: state = b == 45 ? .startDash : b == 62 ? .end : .comment
                        if b == 62 { return j + 1 }
                    case .startDash: if b == 62 { return j + 1 }; state = b == 45 ? .end : .comment
                    case .comment: if b == 45 { state = .endDash }
                    case .endDash: state = b == 45 ? .end : .comment
                    case .end:
                        if b == 62 { return j + 1 }
                        state = b == 33 ? .bang : b == 45 ? .end : .comment
                    case .bang:
                        if b == 62 { return j + 1 }
                        state = b == 45 ? .endDash : .comment
                    }
                    j += 1
                }
                return n
            }

            func matchesName(_ at: Int, _ name: [UInt8]) -> Bool {
                guard at + name.count < n else { return false }
                for (offset, b) in name.enumerated() where lower(bytes[at + offset]) != b { return false }
                let after = bytes[at + name.count]
                return isSpace(after) || after == 47 || after == 62
            }

            // Why: script data has escaped and double-escaped states in which </script> does not end the element
            func skipScript(_ start: Int) -> Int {
                enum State { case data, escapeStart, escapeStartDash, escaped, escapedDash, escapedDashDash
                    case double, doubleDash, doubleDashDash }
                let script = Array("script".utf8)
                var state = State.data
                var j = start
                while j < n {
                    let b = bytes[j]
                    switch state {
                    case .data:
                        if b == 60 {
                            if j + 1 < n, bytes[j + 1] == 47, matchesName(j + 2, script) { return j }
                            if j + 1 < n, bytes[j + 1] == 33 { state = .escapeStart; j += 2; continue }
                        }
                    case .escapeStart, .escapeStartDash:
                        if b == 45 {
                            state = state == .escapeStart ? .escapeStartDash : .escapedDashDash
                        } else {
                            state = .data
                            continue
                        }
                    case .escaped, .escapedDash, .escapedDashDash:
                        if b == 45 {
                            state = state == .escaped ? .escapedDash : .escapedDashDash
                        } else if b == 60 {
                            if j + 1 < n, bytes[j + 1] == 47, matchesName(j + 2, script) { return j }
                            if matchesName(j + 1, script) {
                                state = .double
                                j += 1 + script.count
                                continue
                            }
                            state = .escaped
                        } else if b == 62 && state == .escapedDashDash {
                            state = .data
                        } else {
                            state = .escaped
                        }
                    case .double, .doubleDash, .doubleDashDash:
                        if b == 45 {
                            state = state == .double ? .doubleDash : .doubleDashDash
                        } else if b == 60 {
                            if j + 1 < n, bytes[j + 1] == 47, matchesName(j + 2, script) {
                                state = .escaped
                                j += 2 + script.count
                                continue
                            }
                            state = .double
                        } else if b == 62 && state == .doubleDashDash {
                            state = .data
                        } else {
                            state = .double
                        }
                    }
                    j += 1
                }
                return n
            }

            var lastEnd: [[UInt8]: Int] = [:]
            func lastEndTag(_ name: [UInt8]) -> Int {
                if let known = lastEnd[name] { return known }
                var found = -1
                var j = n - name.count - 2
                while j >= 0 {
                    if bytes[j] == 60, bytes[j + 1] == 47,
                       name.indices.allSatisfy({ lower(bytes[j + 2 + $0]) == name[$0] }) { found = j; break }
                    j -= 1
                }
                lastEnd[name] = found
                return found
            }
            func startsLetter(_ at: Int) -> Bool {
                guard at < n else { return false }
                if bytes[at] < 128 { return isAlpha(bytes[at]) }
                var end = at + 1
                while end < n, end < at + 4, bytes[end] & 0xC0 == 0x80 { end += 1 }
                guard let scalar = String(decoding: bytes[at..<end], as: UTF8.self).unicodeScalars.first else { return false }
                return Character(scalar).isLetter
            }

            // Why: SwiftSoup ends a title or textarea at the next tag when no matching end tag follows anywhere
            func skipRaw(_ start: Int, _ name: [UInt8], rcdata: Bool) -> Int {
                var j = start
                while j + 1 < n {
                    if bytes[j] == 60 {
                        if bytes[j + 1] == 47, matchesName(j + 2, name) { return j }
                        if rcdata, startsLetter(j + 1), lastEndTag(name) < j + 1 {
                            rcdataBroken = true
                            return j
                        }
                    }
                    j += 1
                }
                return n
            }

            // Why: a tag that ended a title early must leave a tag behind, or the title would swallow what follows
            func strip(_ range: Range<Int>, _ tag: Int32?, afterBreak: Bool) {
                if let tag { suppressed[tag, default: 0] += 1 }
                removals.append(range)
                if afterBreak {
                    framed.insert(range.lowerBound)
                    model.process(.start(T.frame, key: 0, selfClosing: false, hidden: false))
                }
            }

            scan: while i < n {
                guard bytes[i] == 60 else {
                    var j = i
                    while j < n, bytes[j] != 60 { j += 1 }
                    scanText(i, j)
                    i = j
                    continue
                }
                let start = i
                guard i + 1 < n else { scanText(i, n); break }
                let next = bytes[i + 1]
                if next == 33 {
                    flushText()
                    if i + 3 < n, bytes[i + 2] == 45, bytes[i + 3] == 45 {
                        i = skipComment(i + 4)
                    } else if i + 8 < n, bytes[(i + 2)..<(i + 9)].elementsEqual("[CDATA[".utf8) {
                        var j = i + 9
                        while j + 2 < n, !(bytes[j] == 93 && bytes[j + 1] == 93 && bytes[j + 2] == 62) { j += 1 }
                        let end = j + 2 < n ? j + 3 : n
                        scanText(i + 9, min(j, n))
                        i = end
                    } else {
                        i = skipUntil(i + 2, 62)
                    }
                    continue
                }
                if next == 63 {
                    flushText()
                    i = skipUntil(i + 2, 62)
                    continue
                }
                let isEnd = next == 47
                if isEnd {
                    guard i + 2 < n else { scanText(i, n); break }
                    if bytes[i + 2] == 62 { i += 3; continue }
                    if !isAlpha(bytes[i + 2]) {
                        flushText()
                        i = skipUntil(i + 2, 62)
                        continue
                    }
                } else if !isAlpha(next) {
                    scanText(i, i + 1)
                    i += 1
                    continue
                }
                let afterBreak = rcdataBroken
                rcdataBroken = false
                guard let tag = readTag(i + (isEnd ? 2 : 1)) else { break }
                let range = start..<tag.end
                let id = intern(tag.name)
                i = tag.end
                flushText()
                if isEnd {
                    if let count = suppressed[id], count > 0 {
                        suppressed[id] = count - 1
                        removals.append(range)
                    } else {
                        model.process(.end(id))
                    }
                    continue
                }
                let flags = Int(id) < model.flags.count ? model.flags[Int(id)] : []
                let keyID = flags.contains(.formatter) || id == T.a ? key(tag) : 0
                var hidden = false
                if id == T.input {
                    guard let isHidden = hiddenInput(tag) else {
                        if model.inTableMode && model.pending > 0 { strip(range, nil, afterBreak: afterBreak); continue }
                        model.process(.start(id, key: 0, selfClosing: tag.selfClosing, hidden: false))
                        continue
                    }
                    hidden = isHidden
                }
                let leaf = flags.contains(.void) || flags.contains(.rcdata) || flags.contains(.rawtext) || id == T.script
                    || id == T.plaintext || id == T.html || id == T.body || id == T.head
                if !leaf {
                    let effective = model.depth + model.pending
                    let over = id == T.a ? effective >= 2 * maxDepth : effective >= maxDepth
                    let overTable = id == T.table && model.tables >= maxTableDepth
                    // Why: a link closes any open link first, so links add at most one entry per marker and need no cap
                    let capped = flags.contains(.formatter) && model.activeCount >= maxReopened
                    let reopens = flags.contains(.formatter) || id == T.a
                    let tooManyReopens = capped || (reopens && model.reopenIsAmbiguous(id, key: keyID))
                    if over || overTable || tooManyReopens {
                        strip(range, id, afterBreak: afterBreak)
                        continue
                    }
                }
                model.raw = .none
                model.process(.start(id, key: keyID, selfClosing: tag.selfClosing, hidden: hidden))
                switch model.raw {
                case .none: break
                case .plaintext: break scan
                case .script: i = skipScript(i)
                case .rcdata, .rawtext: i = skipRaw(i, tag.name, rcdata: model.raw == .rcdata)
                }
                model.raw = .none
            }
            guard !removals.isEmpty else { return (html, false) }
            let removedCount = removals.reduce(0) { $0 + $1.count }
            let outCount = n - removedCount + removals.count + 7 * framed.count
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
                    // Why: a lone < left before a removed tag must not join the text after it into a new tag
                    if framed.contains(r.lowerBound) {
                        for b in "<frame>".utf8 {
                            dst[written] = b
                            written += 1
                        }
                    } else if written > 0, dst[written - 1] == 60 {
                        dst[written] = 32
                        written += 1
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
