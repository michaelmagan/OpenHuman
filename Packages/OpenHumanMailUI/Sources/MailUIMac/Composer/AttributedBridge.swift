import AppKit
import MailFeatures
import MailRender
import MailTheme

public struct InlineImageContent {
    public var image: NSImage
    public var data: Data?
    public var fileExtension: String

    public init(image: NSImage, data: Data?, fileExtension: String) {
        self.image = image
        self.data = data
        self.fileExtension = fileExtension
    }

    public static func load(_ url: URL?) -> InlineImageContent? {
        guard let url, let data = try? Data(contentsOf: url), let image = NSImage(data: data) else { return nil }
        return InlineImageContent(image: image, data: data, fileExtension: url.pathExtension.lowercased())
    }
}

@MainActor
public struct AttributedBridge {
    public let font: NSFont
    public let textColor: NSColor
    public let linkColor: NSColor
    public let placeholderColor: NSColor
    public let ghostColor: NSColor
    public let lineHeight: CGFloat?
    public let maxImageFraction: CGFloat
    /// How much larger than their stored size pictures are drawn: the app zoom. The stored and sent sizes never change.
    public let imageZoom: CGFloat

    /// Marks a quoted paragraph. The value is an `Int`, the paragraph's quote depth: 1 inside one quote, 2 inside a quote
    /// within a quote, and so on. Absent means not quoted. Any other value that is present (such as `true`) counts as
    /// depth 1; read it with `quoteDepth(_:)`. Every character of the paragraph, its terminator included, carries the same
    /// value, and the paragraph style is indented by `quoteIndent` per level (`paragraphStyle(lists:quoteDepth:)`).
    public static let quoteKey = NSAttributedString.Key("dev.openhuman.mail.composer.quote")
    /// Optional companion to `quoteKey`: an `[Int]` with one entry per quote level, outermost first, giving how many of
    /// the paragraph's list levels enclose that quote. Absent means every quote encloses all of the paragraph's lists
    /// (a list inside a quote), which is what quoting paragraphs in the editor makes. `[1]` on a paragraph in one list is
    /// a quote inside that list's item (`<li><blockquote>`). It is ignored unless it has one entry per quote level, none
    /// above the paragraph's list count and none below the one before it.
    public static let quoteListDepthsKey = NSAttributedString.Key("dev.openhuman.mail.composer.quoteListDepths")
    /// The marks the bridge gave a run, as a `RichTextDocument.Marks` raw value, with `marksFamilyKey` naming the font
    /// family it chose for them. While the run's font is still of that family, bold and italic are read from the font, so
    /// the Font menu can change them; code is always read from here. When the font is of another family, AppKit has
    /// substituted a fallback font for some characters (a monospaced one for box drawing, the emoji font inside bold
    /// text), and all three are read from here, so the fallback adds or drops no mark. Text without it, such as a foreign
    /// paste, is read from its font's traits.
    public static let marksKey = NSAttributedString.Key("dev.openhuman.mail.composer.marks")
    public static let marksFamilyKey = NSAttributedString.Key("dev.openhuman.mail.composer.marksFamily")
    public static let inlineImageKey = NSAttributedString.Key("dev.openhuman.mail.composer.inlineImage")
    public static let inlineImageAltKey = NSAttributedString.Key("dev.openhuman.mail.composer.inlineImageAlt")
    static let quoteIndent: CGFloat = 12
    static let listIndent: CGFloat = 24
    static let markerGap: CGFloat = 6
    static let unsizedImageWidth: CGFloat = 480

    /// The quote depth a `quoteKey` value stands for: 0 when absent, otherwise at least 1
    public static func quoteDepth(_ value: Any?) -> Int {
        guard let value else { return 0 }
        return max(value as? Int ?? 1, 1)
    }

    public init(theme: ThemeTokens, imageZoom: CGFloat = CGFloat(AppZoom.shared.factor)) {
        self.imageZoom = imageZoom > 0 && imageZoom.isFinite ? imageZoom : 1
        font = theme.typeBody.font
        textColor = theme.textPrimary.nsColor
        linkColor = theme.component.link.text.nsColor
        placeholderColor = theme.textTertiary.nsColor
        ghostColor = theme.textSecondary.nsColor
        lineHeight = theme.typeBody.lineHeight
        maxImageFraction = Self.imageFraction(percent: theme.readerMaxImageWidth)
    }

    // The reader's own image cap, so a draft shows a picture as wide as the sent copy will be
    static func imageFraction(percent: Double) -> CGFloat {
        percent.isFinite && percent > 0 ? CGFloat(min(max(percent, 10), 100)) / 100 : 1
    }

    public init(font: NSFont, textColor: NSColor = .textColor, linkColor: NSColor = .linkColor,
                placeholderColor: NSColor = .placeholderTextColor, lineHeight: CGFloat? = nil,
                ghostColor: NSColor = .secondaryLabelColor, maxImageFraction: CGFloat = 1, imageZoom: CGFloat = 1) {
        self.font = font
        self.maxImageFraction = maxImageFraction
        self.imageZoom = imageZoom > 0 && imageZoom.isFinite ? imageZoom : 1
        self.textColor = textColor
        self.linkColor = linkColor
        self.placeholderColor = placeholderColor
        self.ghostColor = ghostColor
        self.lineHeight = lineHeight
    }

    public var typingAttributes: [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor, Self.marksKey: 0]
        if let family = font.familyName { attrs[Self.marksFamilyKey] = family }
        if let style = paragraphStyle() { attrs[.paragraphStyle] = style }
        return attrs
    }

    public var placeholderAttributes: [NSAttributedString.Key: Any] {
        var attrs = typingAttributes
        attrs[.foregroundColor] = placeholderColor
        return attrs
    }

    public var ghostAttributes: [NSAttributedString.Key: Any] {
        var attrs = typingAttributes
        attrs[.foregroundColor] = ghostColor
        return attrs
    }

    public var lineHeightValue: CGFloat {
        lineHeight ?? ceil(font.ascender - font.descender + font.leading)
    }

    func paragraphStyle(lists: [NSTextList] = [], quoted: Bool = false) -> NSMutableParagraphStyle? {
        paragraphStyle(lists: lists, quoteDepth: quoted ? 1 : 0)
    }

    /// The style of a paragraph in `lists` (outermost first) and `quoteDepth` quotes, each quote indented `quoteIndent`.
    /// A list paragraph that opens with its marker hangs the marker in the indent. A `continuation`, a later paragraph of
    /// the same item, has no marker and starts at the item's text; `document(_:)` reads a list paragraph that does not
    /// hang as one, so text in it that starts with a tab is never taken for a marker.
    func paragraphStyle(lists: [NSTextList] = [], quoteDepth: Int, continuation: Bool = false) -> NSMutableParagraphStyle? {
        guard lineHeight != nil || !lists.isEmpty || quoteDepth > 0 else { return nil }
        let style = NSMutableParagraphStyle()
        if let lineHeight {
            style.minimumLineHeight = lineHeight
            style.maximumLineHeight = lineHeight
        }
        let quote = CGFloat(max(quoteDepth, 0)) * Self.quoteIndent
        var indent = quote
        if !lists.isEmpty {
            style.textLists = lists
            indent += CGFloat(lists.count) * Self.listIndent
            // Right-aligned so a wide number such as "10." still ends before the item text
            style.tabStops = [NSTextTab(textAlignment: .right, location: indent - Self.markerGap),
                              NSTextTab(textAlignment: .left, location: indent)]
            style.defaultTabInterval = Self.listIndent
            style.headIndent = indent
            style.firstLineHeadIndent = continuation ? indent : quote
        } else {
            style.headIndent = indent
            style.firstLineHeadIndent = indent
        }
        return style
    }

    public func attributedString(_ document: RichTextDocument,
                                 images: (InlineImageRef) -> InlineImageContent? = { _ in nil }) -> NSAttributedString {
        var builder = Builder()
        for (index, block) in document.blocks.filter(Self.laysOut).enumerated() {
            if index > 0 { separator(&builder) }
            append(block, in: Nesting(), to: &builder, images: images)
        }
        Self.uncapLineHeights(in: builder.out)
        return builder.out
    }

    // Where a paragraph sits: its lists, outermost first, and for each quote around it, outermost first, how many of
    // those lists enclose the quote
    struct Nesting {
        var lists: [NSTextList] = []
        var quotes: [Int] = []
    }

    private struct Builder {
        let out = NSMutableAttributedString()
        // A list item's marker, waiting for the item's first paragraph. An item that opens with a nested list gets both
        // markers on one line.
        var marker: String?
        // The next block continues the current paragraph: a picture next to text in a list item
        var joining = false
        // The paragraph attributes of the paragraph the next line break ends, so the break belongs to it
        var paragraph: [NSAttributedString.Key: Any] = [:]
    }

    private func separator(_ builder: inout Builder) {
        builder.out.append(NSAttributedString(string: "\n", attributes: typingAttributes.merging(builder.paragraph) { $1 }))
    }

    private func append(_ block: RichTextDocument.Block, in nesting: Nesting, to builder: inout Builder,
                        images: (InlineImageRef) -> InlineImageContent?) {
        switch block {
        case .paragraph(let inlines):
            let start = builder.out.length
            let marked = takeMarker(&builder)
            for inline in inlines { append(inline, marks: [], link: nil, to: builder.out) }
            applyParagraph(nesting, marked: marked, from: start, to: &builder)
        case .image(let ref):
            let start = builder.out.length
            let marked = takeMarker(&builder)
            builder.out.append(imageCharacter(ref, content: images(ref)))
            applyParagraph(nesting, marked: marked, from: start, to: &builder)
        case .list(let ordered, let items, let first):
            let list = NSTextList(markerFormat: Self.markerFormat(ordered: ordered, depth: nesting.lists.count), options: 0)
            let number = RichTextDocument.listStart(first, ordered: ordered) ?? 1
            list.startingItemNumber = number
            var inner = nesting
            inner.lists.append(list)
            for (i, item) in items.enumerated() {
                if i > 0 { separator(&builder) }
                builder.marker = (builder.marker ?? "") + Self.marker(list, number: number + i)
                let shown = item.filter(Self.laysOut)
                let content = shown.isEmpty ? [RichTextDocument.Block.paragraph([])] : shown
                for (j, block) in content.enumerated() {
                    if j > 0 {
                        if Self.joins(content[j - 1], block) { builder.joining = true } else { separator(&builder) }
                    }
                    append(block, in: inner, to: &builder, images: images)
                }
            }
        case .quote(let blocks):
            var inner = nesting
            inner.quotes.append(nesting.lists.count)
            for (i, block) in blocks.filter(Self.laysOut).enumerated() {
                if i > 0 { separator(&builder) }
                append(block, in: inner, to: &builder, images: images)
            }
        }
    }

    // An empty quote or list has no line to show, so it gets no line break either
    static func laysOut(_ block: RichTextDocument.Block) -> Bool {
        switch block {
        case .paragraph, .image: return true
        case .list(_, let items, _): return !items.isEmpty
        case .quote(let blocks): return blocks.contains(where: laysOut)
        }
    }

    private func takeMarker(_ builder: inout Builder) -> Bool {
        guard let marker = builder.marker else { return false }
        builder.out.append(NSAttributedString(string: marker, attributes: typingAttributes))
        builder.marker = nil
        return true
    }

    private func applyParagraph(_ nesting: Nesting, marked: Bool, from start: Int, to builder: inout Builder) {
        if builder.joining {
            builder.joining = false
        } else {
            builder.paragraph = paragraphAttributes(nesting, continuation: !marked)
        }
        guard !builder.paragraph.isEmpty, builder.out.length > start else { return }
        builder.out.addAttributes(builder.paragraph, range: NSRange(location: start, length: builder.out.length - start))
    }

    func paragraphAttributes(_ nesting: Nesting, continuation: Bool = false) -> [NSAttributedString.Key: Any] {
        guard !nesting.lists.isEmpty || !nesting.quotes.isEmpty else { return [:] }
        var attrs: [NSAttributedString.Key: Any] = [:]
        if let style = paragraphStyle(lists: nesting.lists, quoteDepth: nesting.quotes.count, continuation: continuation) {
            attrs[.paragraphStyle] = style
        }
        if !nesting.quotes.isEmpty {
            attrs[Self.quoteKey] = nesting.quotes.count
            if nesting.quotes.contains(where: { $0 > 0 }) { attrs[Self.quoteListDepthsKey] = nesting.quotes }
        }
        return attrs
    }

    // Inside a list item a picture shares the line of the text next to it, as it did before the draft was saved
    static func joins(_ before: RichTextDocument.Block, _ after: RichTextDocument.Block) -> Bool {
        func inline(_ block: RichTextDocument.Block) -> Bool {
            switch block {
            case .paragraph, .image: return true
            case .list, .quote: return false
            }
        }
        return inline(before) && inline(after) && (isImage(before) || isImage(after))
    }

    static func isImage(_ block: RichTextDocument.Block) -> Bool {
        if case .image = block { return true }
        return false
    }

    func imageCharacter(_ ref: InlineImageRef, content: InlineImageContent?) -> NSAttributedString {
        let attachment = InlineImageAttachment()
        var wrapper: FileWrapper?
        if let content, let data = content.data {
            wrapper = FileWrapper(regularFileWithContents: data)
            wrapper?.preferredFilename = Self.attachmentName(contentID: ref.contentID, fileExtension: content.fileExtension)
        }
        attachment.show(content?.image ?? Self.missingImage, file: wrapper)
        if content == nil { attachment.declared = InlineImageAttachment.Declared(width: ref.width, height: ref.height) }
        let size = Self.displaySize(ref: ref, image: content?.image)
        attachment.size = size
        attachment.natural = content.flatMap { Self.naturalSize($0.image) } ?? size
        attachment.maxFraction = maxImageFraction
        attachment.zoom = imageZoom
        attachment.bounds = CGRect(origin: .zero, size: size)
        var attrs = typingAttributes
        attrs[.attachment] = attachment
        attrs[Self.inlineImageKey] = ref.contentID
        if let alt = ref.alt, !alt.isEmpty { attrs[Self.inlineImageAltKey] = alt }
        return NSAttributedString(string: "\u{FFFC}", attributes: attrs)
    }

    static let missingImage: NSImage = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        ?? NSImage(size: NSSize(width: 24, height: 24))

    static func displaySize(ref: InlineImageRef, image: NSImage?) -> CGSize {
        if let size = ref.size { return InlineImageSizing.fit(size, maxWidth: InlineImageSizing.maximumSide) }
        let natural = image.flatMap(naturalSize) ?? CGSize(width: 24, height: 24)
        return InlineImageSizing.fit(natural, maxWidth: unsizedImageWidth)
    }

    // In points: a Retina screenshot of 1840 pixels says 144 dpi and is 920 points wide
    static func naturalSize(_ image: NSImage) -> CGSize? {
        let size = image.size
        if size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite { return size }
        guard let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return nil }
        return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
    }

    static func attachmentName(contentID: String, fileExtension: String) -> String {
        fileExtension.isEmpty ? contentID : contentID + "." + fileExtension
    }

    static func contentID(fromAttachmentName name: String) -> String? {
        let base = (name as NSString).deletingPathExtension
        return base.isEmpty ? nil : base
    }

    static func uncapLineHeights(in text: NSMutableAttributedString, range: NSRange? = nil) {
        let scope = range ?? NSRange(location: 0, length: text.length)
        guard scope.length > 0, NSMaxRange(scope) <= text.length else { return }
        let ns = text.string as NSString
        var paragraphs: [NSRange] = []
        text.enumerateAttribute(inlineImageKey, in: scope) { value, found, _ in
            guard value != nil else { return }
            paragraphs.append(ns.paragraphRange(for: found))
        }
        for paragraph in paragraphs where paragraph.length > 0 {
            let current = text.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle
            let style = (current?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            guard style.maximumLineHeight != 0 || current == nil else { continue }
            style.maximumLineHeight = 0
            text.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
    }

    private func append(_ inline: RichTextDocument.Inline, marks: RichTextDocument.Marks, link: URL?,
                        to out: NSMutableAttributedString) {
        switch inline {
        case .text(let text, let own):
            out.append(NSAttributedString(string: text, attributes: attributes(marks.union(own), link: link)))
        case .link(let url, let inner):
            for i in inner { append(i, marks: marks, link: url, to: out) }
        case .lineBreak:
            out.append(NSAttributedString(string: "\u{2028}", attributes: attributes(marks, link: nil)))
        case .mention(let mention):
            let label = "@" + ((mention.name?.isEmpty == false ? mention.name : nil) ?? mention.email)
            out.append(NSAttributedString(string: label,
                                          attributes: attributes(marks, link: URL(string: "mailto:" + mention.email))))
        }
    }

    func attributes(_ marks: RichTextDocument.Marks, link: URL?) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: textColor, Self.marksKey: marks.rawValue]
        if let style = paragraphStyle() { attrs[.paragraphStyle] = style }
        var f = marks.contains(.code) ? NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular) : font
        var traits: NSFontDescriptor.SymbolicTraits = []
        if marks.contains(.bold) { traits.insert(.bold) }
        if marks.contains(.italic) { traits.insert(.italic) }
        if !traits.isEmpty {
            let descriptor = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(traits))
            f = NSFont(descriptor: descriptor, size: f.pointSize) ?? f
        }
        attrs[.font] = f
        if let family = f.familyName { attrs[Self.marksFamilyKey] = family }
        if marks.contains(.underline) { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if marks.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let link {
            attrs[.link] = link
            attrs[.foregroundColor] = linkColor
        }
        return attrs
    }

    public func document(_ text: NSAttributedString) -> RichTextDocument {
        let ns = text.string as NSString
        let outline = Outline()
        for range in Self.paragraphRanges(in: ns) {
            let at = range.location < text.length ? range.location : nil
            let style = at.flatMap { text.attribute(.paragraphStyle, at: $0, effectiveRange: nil) as? NSParagraphStyle }
            let lists = style?.textLists ?? []
            let depth = Self.quoteDepth(at.flatMap { text.attribute(Self.quoteKey, at: $0, effectiveRange: nil) })
            let listDepths = at.flatMap { text.attribute(Self.quoteListDepthsKey, at: $0, effectiveRange: nil) }
            let path = Self.path(lists: lists, quotes: Self.quoteListDepths(listDepths, depth: depth, lists: lists.count))
            let hangs = style.map { $0.firstLineHeadIndent < $0.headIndent } ?? false
            let (markers, content) = lists.isEmpty
                ? (count: 0, content: range) : Self.markers(range, in: ns, lists: lists, hangs: hangs)
            outline.add(self.blocks(in: text.attributedSubstring(from: content)), at: path, newItems: markers)
        }
        var blocks = outline.finish()
        if blocks == [.paragraph([])] { blocks = [] }
        return RichTextDocument(blocks: blocks).normalized
    }

    static let paragraphSeparators = CharacterSet(charactersIn: "\n\r\u{2029}")

    // Each of LF, CR and U+2029 ends a paragraph; searched by Foundation rather than one character at a time
    static func paragraphRanges(in ns: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        var start = 0
        while start < ns.length {
            let found = ns.rangeOfCharacter(from: paragraphSeparators, options: .literal,
                                            range: NSRange(location: start, length: ns.length - start))
            guard found.location != NSNotFound else { break }
            ranges.append(NSRange(location: start, length: found.location - start))
            start = found.location + 1
        }
        ranges.append(NSRange(location: start, length: ns.length - start))
        return ranges
    }

    // The `quoteListDepthsKey` value when it fits the paragraph, otherwise every quote around all of its lists
    static func quoteListDepths(_ value: Any?, depth: Int, lists: Int) -> [Int] {
        if let depths = value as? [Int], depths.count == depth, zip(depths, depths.dropFirst()).allSatisfy({ $0 <= $1 }),
           depths.allSatisfy({ (0...lists).contains($0) }) {
            return depths
        }
        return Array(repeating: 0, count: depth)
    }

    enum Container {
        case quote
        case list(NSTextList)

        func matches(_ other: Container) -> Bool {
            switch (self, other) {
            case (.quote, .quote): return true
            case (.list(let a), .list(let b)): return a === b
            default: return false
            }
        }
    }

    // The containers around a paragraph, outermost first
    static func path(lists: [NSTextList], quotes: [Int]) -> [Container] {
        var path: [Container] = []
        var pending = quotes[...]
        for level in 0...lists.count {
            while pending.first == level {
                path.append(.quote)
                pending = pending.dropFirst()
            }
            if level < lists.count { path.append(.list(lists[level])) }
        }
        return path
    }

    // How many list markers open the paragraph, one for each of its innermost lists that starts an item here, and the
    // range after them. Each must read as its list's marker, so a later paragraph of an item whose text starts with a
    // tab stays text. A foreign list whose marker text this does not recognise still starts an item when its paragraph
    // hangs the marker in the indent.
    static func markers(_ range: NSRange, in ns: NSString, lists: [NSTextList],
                        hangs: Bool) -> (count: Int, content: NSRange) {
        var tokens: [String] = []
        var ends = [range]
        while tokens.count < lists.count {
            let rest = ends[ends.count - 1]
            let next = droppingMarker(rest, in: ns)
            guard next != rest else { break }
            tokens.append(ns.substring(with: NSRange(location: rest.location, length: next.location - rest.location)))
            ends.append(next)
        }
        var count = tokens.count
        while count > 0 {
            let levels = lists[(lists.count - count)...]
            let first = isMarker(tokens[0], of: levels[levels.startIndex]) || (hangs && count == 1)
            if first, zip(tokens[1..<count], levels.dropFirst()).allSatisfy({ isMarker($0, of: $1) }) { break }
            count -= 1
        }
        return (count, ends[count])
    }

    // A bullet list's marker is its bullet. A numbered one's is the format's text around a number or letter count,
    // with the period `marker(_:number:)` adds when the format has no punctuation of its own.
    static func isMarker(_ token: String, of list: NSTextList) -> Bool {
        guard isOrdered(list) else { return token == marker(list, number: 1) }
        guard token.count > 2, token.hasPrefix("\t"), token.hasSuffix("\t") else { return false }
        var label = Substring(token.dropFirst().dropLast())
        let format = list.markerFormat.rawValue
        if let open = format.firstIndex(of: "{"), let close = format[open...].firstIndex(of: "}") {
            let before = format[..<open]
            let after = format[format.index(after: close)...]
            guard label.hasPrefix(before) else { return false }
            label = label.dropFirst(before.count)
            if label.hasSuffix(after), !after.isEmpty {
                label = label.dropLast(after.count)
            } else if label.hasSuffix(".") {
                label = label.dropLast()
            } else {
                return false
            }
        } else if label.hasSuffix(".") {
            label = label.dropLast()
        }
        return !label.isEmpty && label.count <= 12 && label.allSatisfy { $0.isNumber || $0.isLetter }
    }

    // Rebuilds the nesting from each paragraph's containers: a paragraph stays in the containers it shares with the one
    // before, a marker starts a new item, and a list paragraph without one continues the current item
    @MainActor
    final class Outline {
        @MainActor
        final class Node {
            let container: Container?
            var blocks: [RichTextDocument.Block] = []
            var items: [[RichTextDocument.Block]] = []

            init(_ container: Container?) {
                self.container = container
                if case .list = container { items = [[]] }
            }

            func add(_ block: RichTextDocument.Block) {
                guard case .list = container else { return blocks.append(block) }
                if items.isEmpty { items.append([]) }
                items[items.count - 1].append(block)
            }

            var block: RichTextDocument.Block? {
                switch container {
                case .quote: return blocks.isEmpty ? nil : .quote(blocks)
                case .list(let list):
                    let ordered = AttributedBridge.isOrdered(list)
                    return .list(ordered: ordered, items: items,
                                 start: RichTextDocument.listStart(list.startingItemNumber, ordered: ordered))
                case nil: return nil
                }
            }
        }

        private var stack = [Node(nil)]

        func add(_ content: [RichTextDocument.Block], at path: [Container], newItems: Int) {
            var kept = 0
            while kept < path.count, kept + 1 < stack.count, stack[kept + 1].container?.matches(path[kept]) == true {
                kept += 1
            }
            var restart = false
            let lists = path.indices.filter { if case .list = path[$0] { true } else { false } }
            if newItems > 0, newItems <= lists.count {
                let outermost = lists[lists.count - newItems]
                if kept > outermost {
                    kept = outermost + 1
                    restart = true
                }
            }
            while stack.count > kept + 1 { close() }
            if restart { stack[stack.count - 1].items.append([]) }
            for container in path[kept...] { stack.append(Node(container)) }
            for block in content { stack[stack.count - 1].add(block) }
        }

        func finish() -> [RichTextDocument.Block] {
            while stack.count > 1 { close() }
            return stack[0].blocks
        }

        private func close() {
            let node = stack.removeLast()
            if let block = node.block { stack[stack.count - 1].add(block) }
        }
    }

    func blocks(in paragraph: NSAttributedString) -> [RichTextDocument.Block] {
        let ns = paragraph.string as NSString
        var out: [RichTextDocument.Block] = []
        var start = 0
        var hasImage = false
        func text(upTo end: Int) {
            guard end > start else { return }
            let inlines = self.inlines(paragraph.attributedSubstring(from: NSRange(location: start, length: end - start)))
            if !inlines.isEmpty { out.append(.paragraph(inlines)) }
        }
        paragraph.enumerateAttribute(Self.inlineImageKey, in: NSRange(location: 0, length: paragraph.length)) { value, range, _ in
            guard let contentID = value as? String else { return }
            for index in range.location..<NSMaxRange(range) where ns.character(at: index) == 0xFFFC {
                text(upTo: index)
                out.append(.image(imageRef(contentID, at: index, in: paragraph)))
                hasImage = true
                start = index + 1
            }
        }
        guard hasImage else { return [.paragraph(inlines(paragraph))] }
        text(upTo: ns.length)
        return out
    }

    func imageRef(_ contentID: String, at index: Int, in text: NSAttributedString) -> InlineImageRef {
        let attachment = text.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment
        let found = text.attribute(Self.inlineImageAltKey, at: index, effectiveRange: nil) as? String
        let alt = found?.isEmpty == false ? found : nil
        if let declared = (attachment as? InlineImageAttachment)?.declared {
            return InlineImageRef(contentID: contentID, width: declared.width, height: declared.height, alt: alt)
        }
        let size = (attachment as? InlineImageAttachment)?.size ?? attachment?.bounds.size ?? .zero
        return InlineImageRef(contentID: contentID, width: size.width > 0 ? Int(size.width.rounded()) : nil,
                              height: size.height > 0 ? Int(size.height.rounded()) : nil, alt: alt)
    }

    func inlines(_ text: NSAttributedString) -> [RichTextDocument.Inline] {
        var out: [RichTextDocument.Inline] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attrs, range, _ in
            let raw = (text.string as NSString).substring(with: range).replacingOccurrences(of: "\u{FFFC}", with: "")
            let marks = Self.marks(attrs)
            var runs: [RichTextDocument.Inline] = []
            let pieces = raw.components(separatedBy: "\u{2028}")
            for (i, piece) in pieces.enumerated() {
                if i > 0 { runs.append(.lineBreak) }
                if !piece.isEmpty { runs.append(.text(piece, marks)) }
            }
            if let url = Self.link(attrs[.link]), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                if case .link(let previous, let inner)? = out.last, previous == url {
                    out[out.count - 1] = .link(url, inner + runs)
                } else {
                    out.append(.link(url, runs))
                }
            } else {
                out.append(contentsOf: runs)
            }
        }
        return out
    }

    static func marks(_ attrs: [NSAttributedString.Key: Any]) -> RichTextDocument.Marks {
        var marks: RichTextDocument.Marks = []
        let font = attrs[.font] as? NSFont
        let traits = font?.fontDescriptor.symbolicTraits ?? []
        if let raw = attrs[marksKey] as? Int {
            let given = RichTextDocument.Marks(rawValue: raw)
            if let font, let family = attrs[marksFamilyKey] as? String, font.familyName == family {
                if traits.contains(.bold) { marks.insert(.bold) }
                if traits.contains(.italic) { marks.insert(.italic) }
                marks.formUnion(given.intersection(.code))
            } else {
                marks = given.intersection([.bold, .italic, .code])
            }
        } else if font != nil {
            if traits.contains(.bold) { marks.insert(.bold) }
            if traits.contains(.italic) { marks.insert(.italic) }
            if traits.contains(.monoSpace) { marks.insert(.code) }
        }
        if let underline = attrs[.underlineStyle] as? Int, underline != 0 { marks.insert(.underline) }
        if let strike = attrs[.strikethroughStyle] as? Int, strike != 0 { marks.insert(.strikethrough) }
        return marks
    }

    static func link(_ value: Any?) -> URL? {
        if let url = value as? URL { return url }
        if let string = value as? String { return URL(string: string) }
        return nil
    }

    // A fresh list from 1, so the shown number never depends on how AppKit applies startingItemNumber
    static func marker(_ list: NSTextList, number: Int) -> String {
        let text = NSTextList(markerFormat: list.markerFormat, options: 0).marker(forItemNumber: number)
        let numbered = isOrdered(list) && text.last.map { $0.isNumber || $0.isLetter } == true
        return "\t" + (numbered ? text + "." : text) + "\t"
    }

    // The period is part of the format so every marker TextKit makes for the list carries it too
    static let numberedFormat = NSTextList.MarkerFormat("{decimal}.")

    static func markerFormat(ordered: Bool, depth: Int) -> NSTextList.MarkerFormat {
        if ordered { return numberedFormat }
        switch depth % 3 {
        case 0: return .disc
        case 1: return .circle
        default: return .square
        }
    }

    // The regular bullet is a faint speck next to body text
    static func bulletFont(size: CGFloat) -> NSFont { .systemFont(ofSize: size, weight: .black) }

    static func isOrdered(_ list: NSTextList) -> Bool {
        list.markerFormat != .disc && list.markerFormat != .circle && list.markerFormat != .square
            && list.markerFormat != .hyphen && list.markerFormat != .diamond && list.markerFormat != .box
            && list.markerFormat != .check
    }

    static func droppingMarker(_ range: NSRange, in ns: NSString) -> NSRange {
        let line = ns.substring(with: range)
        guard line.hasPrefix("\t"), let second = line.dropFirst().firstIndex(of: "\t") else { return range }
        let skip = line.distance(from: line.startIndex, to: line.index(after: second))
        let utf16Skip = (String(line[..<line.index(line.startIndex, offsetBy: skip)]) as NSString).length
        return NSRange(location: range.location + utf16Skip, length: max(0, range.length - utf16Skip))
    }
}

// Holds the size the author chose, which is also the size sent. Like the reader's max-width, it is shown smaller when
// the column is narrower, and the chosen size comes back when the column widens again.
final class InlineImageAttachment: NSTextAttachment {
    struct Declared {
        var width: Int?
        var height: Int?
    }

    var size: CGSize = .zero
    // Set when the picture's bytes were not at hand and a placeholder is shown: the size the draft gave, kept as it was
    // (none stays none), so the placeholder's own size is never saved or sent. A resize makes a new attachment without it.
    var declared: Declared?
    var natural: CGSize = .zero
    var maxFraction: CGFloat = 1
    /// Drawn at `size` times this; `size` stays what the draft stores.
    var zoom: CGFloat = 1
    var picture: NSImage?

    // Setting `image` and `fileWrapper` each clears the other, and the file wrapper's name carries the content id that a
    // copy or a drag pastes back. So the picture is drawn from here, never from the file at its own size.
    func show(_ picture: NSImage, file: FileWrapper?) {
        allowsTextAttachmentView = false
        if let file { fileWrapper = file } else { image = picture }
        self.picture = picture
    }

    override func image(for bounds: CGRect, attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                        textContainer: NSTextContainer?) -> NSImage? {
        picture ?? super.image(for: bounds, attributes: attributes, location: location, textContainer: textContainer)
    }

    override func image(forBounds imageBounds: CGRect, textContainer: NSTextContainer?, characterIndex charIndex: Int) -> NSImage? {
        picture ?? super.image(forBounds: imageBounds, textContainer: textContainer, characterIndex: charIndex)
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment: CGRect,
                                   position: CGPoint) -> CGRect {
        CGRect(origin: .zero, size: shownSize(line: proposedLineFragment.width, container: textContainer,
                                              style: attributes[.paragraphStyle] as? NSParagraphStyle))
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
                                   glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        let style = textContainer?.textView?.textStorage.flatMap { storage in
            charIndex >= 0 && charIndex < storage.length
                ? storage.attribute(.paragraphStyle, at: charIndex, effectiveRange: nil) as? NSParagraphStyle : nil
        }
        return CGRect(origin: .zero, size: shownSize(line: lineFrag.width, container: textContainer, style: style))
    }

    // The room is the line's, and never more than the column inside the paragraph's indents, so a quoted picture
    // keeps clear of the right edge too
    func shownSize(line: CGFloat, container: NSTextContainer?, style: NSParagraphStyle?) -> CGSize {
        var room = line > 1 && line.isFinite ? line : .greatestFiniteMagnitude
        if let container, container.size.width > 1, container.size.width < InlineImageSizing.maximumSide * 10 {
            room = min(room, Self.column(container.size.width - container.lineFragmentPadding * 2, style: style))
        }
        let shown = zoom == 1 ? size : CGSize(width: size.width * zoom, height: size.height * zoom)
        guard room < .greatestFiniteMagnitude else { return shown }
        return InlineImageSizing.fit(shown, maxWidth: room * maxFraction)
    }

    static func column(_ width: CGFloat, style: NSParagraphStyle?) -> CGFloat {
        guard let style else { return width }
        let lead = max(style.headIndent, style.firstLineHeadIndent, 0)
        let end = style.tailIndent > 0 ? min(width, style.tailIndent) : width + min(style.tailIndent, 0)
        return max(end - lead, 1)
    }

    func resized(to size: CGSize) -> InlineImageAttachment {
        let copy = InlineImageAttachment()
        if let picture { copy.show(picture, file: fileWrapper) }
        copy.size = size
        copy.natural = natural
        copy.maxFraction = maxFraction
        copy.zoom = zoom
        copy.bounds = CGRect(origin: .zero, size: size)
        return copy
    }
}
