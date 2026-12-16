import MailFeatures
import MailRender
import MailTheme
import MailUI
import SwiftUI
import UIKit

/// The two-way map between `RichTextDocument` and the attributed text the editor shows. The document is the single
/// source of truth: what the bridge reads back is what is serialised and sent.
@MainActor
struct AttributedBridge {
    let font: UIFont
    let textColor: UIColor
    let linkColor: UIColor
    let placeholderColor: UIColor
    let maxImageFraction: CGFloat

    static let quoteKey = NSAttributedString.Key("dev.openhuman.mail.composer.quote")
    /// On the last line break of a quote whose final line is empty, so that empty line still belongs to the quote.
    static let quoteTailKey = NSAttributedString.Key("dev.openhuman.mail.composer.quoteTail")
    static let inlineImageKey = NSAttributedString.Key("dev.openhuman.mail.composer.inlineImage")
    static let inlineImageAltKey = NSAttributedString.Key("dev.openhuman.mail.composer.inlineImageAlt")
    static let quoteIndent: CGFloat = 12
    static let listIndent: CGFloat = 24
    static let markerGap: CGFloat = 6
    static let unsizedImageWidth: CGFloat = 480

    /// The phone keeps the type token's family and takes its size from Dynamic Type.
    init(theme: ThemeTokens) {
        font = Self.bodyFont(family: theme.typeBody.family)
        textColor = UIColor(theme.textPrimary.color)
        linkColor = UIColor(theme.textLink.color)
        placeholderColor = UIColor(theme.textTertiary.color)
        maxImageFraction = Self.imageFraction(percent: theme.readerMaxImageWidth)
    }

    init(font: UIFont = .preferredFont(forTextStyle: .body), textColor: UIColor = .label, linkColor: UIColor = .link,
         placeholderColor: UIColor = .placeholderText, maxImageFraction: CGFloat = 1) {
        self.font = font
        self.textColor = textColor
        self.linkColor = linkColor
        self.placeholderColor = placeholderColor
        self.maxImageFraction = maxImageFraction
    }

    static func bodyFont(family: FontFamily) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: .body)
        func designed(_ design: UIFontDescriptor.SystemDesign) -> UIFont {
            guard let descriptor = base.fontDescriptor.withDesign(design) else { return base }
            return UIFont(descriptor: descriptor, size: base.pointSize)
        }
        switch family {
        case .system: return base
        case .systemSerif: return designed(.serif)
        case .systemRounded: return designed(.rounded)
        case .systemMono: return designed(.monospaced)
        case .named(let name):
            guard let custom = UIFont(name: name, size: base.pointSize) else { return base }
            return UIFontMetrics(forTextStyle: .body).scaledFont(for: custom)
        }
    }

    // The reader's own image cap, so a draft shows a picture as wide as the sent copy will be
    static func imageFraction(percent: Double) -> CGFloat {
        percent.isFinite && percent > 0 ? CGFloat(min(max(percent, 10), 100)) / 100 : 1
    }

    var typingAttributes: [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
        if let style = paragraphStyle() { attrs[.paragraphStyle] = style }
        return attrs
    }

    func paragraphStyle(lists: [NSTextList] = [], quoted: Bool = false) -> NSMutableParagraphStyle? {
        guard !lists.isEmpty || quoted else { return nil }
        let style = NSMutableParagraphStyle()
        var indent: CGFloat = quoted ? Self.quoteIndent : 0
        if !lists.isEmpty {
            style.textLists = lists
            indent += CGFloat(lists.count) * Self.listIndent
            // Right-aligned so a wide number such as "10." still ends before the item text
            style.tabStops = [NSTextTab(textAlignment: .right, location: indent - Self.markerGap),
                              NSTextTab(textAlignment: .left, location: indent)]
            style.defaultTabInterval = Self.listIndent
            style.headIndent = indent
            style.firstLineHeadIndent = quoted ? Self.quoteIndent : 0
        } else {
            style.headIndent = indent
            style.firstLineHeadIndent = indent
        }
        return style
    }

    // MARK: Document to text

    func attributedString(_ document: RichTextDocument,
                          images: (InlineImageRef) -> InlineImageContent? = { _ in nil }) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let blocks = document.blocks
        for (index, block) in blocks.enumerated() {
            append(block, to: out, lists: [], images: images)
            if index < blocks.count - 1 { out.append(NSAttributedString(string: "\n", attributes: typingAttributes)) }
        }
        carryQuoteTails(in: out)
        return out
    }

    private func append(_ block: RichTextDocument.Block, to out: NSMutableAttributedString, lists: [NSTextList],
                        images: (InlineImageRef) -> InlineImageContent?) {
        switch block {
        case .paragraph(let inlines):
            let start = out.length
            for inline in inlines { append(inline, marks: [], link: nil, to: out) }
            applyParagraph(lists: lists, to: out, from: start)
        case .list(let ordered, let items, let first):
            let list = NSTextList(markerFormat: Self.markerFormat(ordered: ordered, depth: lists.count), options: 0)
            let number = RichTextDocument.listStart(first, ordered: ordered) ?? 1
            list.startingItemNumber = number
            let levels = lists + [list]
            for (i, item) in items.enumerated() {
                if i > 0 { out.append(NSAttributedString(string: "\n", attributes: typingAttributes)) }
                var start = out.length
                let marker = Self.marker(list, number: number + i)
                out.append(NSAttributedString(string: marker, attributes: typingAttributes))
                let paragraphs = item.isEmpty ? [RichTextDocument.Block.paragraph([])] : item
                for (j, inner) in paragraphs.enumerated() {
                    if j > 0, Self.startsNewLine(inner, after: paragraphs[j - 1]) {
                        out.append(NSAttributedString(string: "\n", attributes: typingAttributes))
                        if Self.isList(paragraphs[j - 1]) || Self.isQuote(paragraphs[j - 1]) { start = out.length }
                    }
                    if case .paragraph(let inlines) = inner {
                        for inline in inlines { append(inline, marks: [], link: nil, to: out) }
                    } else if case .list = inner {
                        // An item that starts with a list is a bare marker line above it
                        if j == 0 { out.append(NSAttributedString(string: "\n", attributes: typingAttributes)) }
                        applyParagraph(lists: levels, to: out, from: start)
                        append(inner, to: out, lists: levels, images: images)
                        start = out.length
                    } else if case .quote = inner {
                        let markerEnd = out.length
                        if j > 0 { applyParagraph(lists: levels, to: out, from: start) }
                        append(inner, to: out, lists: levels, images: images)
                        // The item's first line is the quote's first line, marker included
                        if j == 0, out.length > markerEnd {
                            for key in [Self.quoteKey, NSAttributedString.Key.paragraphStyle] {
                                if let value = out.attribute(key, at: markerEnd, effectiveRange: nil) {
                                    out.addAttribute(key, value: value, range: NSRange(location: start, length: markerEnd - start))
                                }
                            }
                        }
                        start = out.length
                    } else {
                        append(inner, to: out, lists: levels, images: images)
                    }
                }
                applyParagraph(lists: levels, to: out, from: start)
            }
            if let last = items.last, last.count > 1, let end = last.last, Self.isEmptyParagraph(end) { markTail(in: out, lists: levels) }
        case .quote(let inner):
            let start = out.length
            for (i, b) in inner.enumerated() {
                if i > 0 { out.append(NSAttributedString(string: "\n", attributes: typingAttributes)) }
                append(b, to: out, lists: lists, images: images)
            }
            if out.length > start {
                let range = NSRange(location: start, length: out.length - start)
                // The value names the quotes around the text, outermost first, by where each began: a quote inside a
                // quote and two quotes in a row both survive the trip
                var paths: [(NSRange, [Int])] = []
                out.enumerateAttribute(Self.quoteKey, in: range, options: .longestEffectiveRangeNotRequired) { value, run, _ in
                    paths.append((run, [Self.quoteID(start: start, lists: lists.count)] + Self.quotePath(value)))
                }
                for (run, path) in paths { out.addAttribute(Self.quoteKey, value: path, range: run) }
                if let last = inner.last, Self.isEmptyParagraph(last) { markTail(in: out, lists: lists) }
                // Each run keeps its own lists, so a list inside the quote is still a list
                var runs: [(NSRange, [NSTextList])] = []
                out.enumerateAttribute(.paragraphStyle, in: range, options: .longestEffectiveRangeNotRequired) { value, run, _ in
                    runs.append((run, (value as? NSParagraphStyle)?.textLists ?? lists))
                }
                for (run, own) in runs {
                    if let style = paragraphStyle(lists: own, quoted: true) { out.addAttribute(.paragraphStyle, value: style, range: run) }
                }
            }
        case .image(let ref):
            out.append(imageCharacter(ref, content: images(ref)))
        }
    }

    // The value is the lists the empty line is in
    private func markTail(in out: NSMutableAttributedString, lists: [NSTextList]) {
        guard out.length > 0, (out.string as NSString).character(at: out.length - 1) == 0x0A else { return }
        out.addAttribute(Self.quoteTailKey, value: lists, range: NSRange(location: out.length - 1, length: 1))
    }

    // The line break that ends an empty last line is the empty line's own, so it takes the quote and the lists too
    func carryQuoteTails(in out: NSMutableAttributedString) {
        var tails: [(Int, [NSTextList])] = []
        out.enumerateAttribute(Self.quoteTailKey, in: NSRange(location: 0, length: out.length)) { value, range, _ in
            if let lists = value as? [NSTextList] { tails.append((NSMaxRange(range) - 1, lists)) }
        }
        for (tail, lists) in tails where tail + 1 < out.length && (out.string as NSString).character(at: tail + 1) == 0x0A {
            let at = NSRange(location: tail + 1, length: 1)
            let path = out.attribute(Self.quoteKey, at: tail, effectiveRange: nil)
            if let path { out.addAttribute(Self.quoteKey, value: path, range: at) }
            if let style = paragraphStyle(lists: lists, quoted: path != nil) { out.addAttribute(.paragraphStyle, value: style, range: at) }
        }
    }

    /// Empty when not quoted; a quote typed by hand carries `true`, which is one quote of its own.
    static func quotePath(_ value: Any?) -> [Int] {
        if let path = value as? [Int] { return path }
        return value == nil ? [] : [-1]
    }

    // A picture shares its line with the text beside it; a list always starts and ends a line of its own
    static func startsNewLine(_ block: RichTextDocument.Block, after previous: RichTextDocument.Block) -> Bool {
        if isList(block) || isList(previous) || isQuote(block) || isQuote(previous) { return true }
        // An empty line has no character to hold its place beside a picture
        if isEmptyParagraph(block) || isEmptyParagraph(previous) { return true }
        return !isImage(block) && !isImage(previous)
    }

    /// Adds blocks to the innermost of `depth` quotes that end `blocks`.
    static func merging(_ blocks: [RichTextDocument.Block], _ added: [RichTextDocument.Block], into depth: Int) -> [RichTextDocument.Block] {
        guard depth > 0 else { return blocks + added }
        guard case .quote(let inside)? = blocks.last else { return blocks + added }
        return Array(blocks.dropLast()) + [.quote(merging(inside, added, into: depth - 1))]
    }

    static func isEmptyParagraph(_ block: RichTextDocument.Block) -> Bool {
        if case .paragraph(let inlines) = block { return inlines.isEmpty }
        return false
    }

    static func isQuote(_ block: RichTextDocument.Block) -> Bool {
        if case .quote = block { return true }
        return false
    }

    /// Where a quote began, and how many lists it sat inside: a quote in a list item is not a list in a quote.
    static func quoteID(start: Int, lists: Int) -> Int { start | (lists << 40) }

    static func quoteListDepth(_ id: Int) -> Int { id < 0 ? 0 : id >> 40 }

    static func isList(_ block: RichTextDocument.Block) -> Bool {
        if case .list = block { return true }
        return false
    }

    static func isImage(_ block: RichTextDocument.Block) -> Bool {
        if case .image = block { return true }
        return false
    }

    func imageCharacter(_ ref: InlineImageRef, content: InlineImageContent?) -> NSAttributedString {
        let attachment = InlineImageAttachment()
        attachment.show(content?.image ?? Self.missingImage)
        let size = Self.displaySize(ref: ref, image: content?.image)
        attachment.size = size
        attachment.natural = content.flatMap { Self.naturalSize($0.image) } ?? size
        attachment.maxFraction = maxImageFraction
        attachment.bounds = CGRect(origin: .zero, size: size)
        var attrs = typingAttributes
        attrs[.attachment] = attachment
        attrs[Self.inlineImageKey] = ref.contentID
        if let alt = ref.alt, !alt.isEmpty { attrs[Self.inlineImageAltKey] = alt }
        return NSAttributedString(string: "\u{FFFC}", attributes: attrs)
    }

    static let missingImage: UIImage = UIImage(systemName: "photo") ?? UIImage()

    static func displaySize(ref: InlineImageRef, image: UIImage?) -> CGSize {
        if let size = ref.size { return InlineImageSizing.fit(size, maxWidth: InlineImageSizing.maximumSide) }
        let natural = image.flatMap(naturalSize) ?? CGSize(width: 24, height: 24)
        return InlineImageSizing.fit(natural, maxWidth: unsizedImageWidth)
    }

    // In points
    static func naturalSize(_ image: UIImage) -> CGSize? {
        let size = image.size
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        return size
    }

    static func attachmentName(contentID: String, fileExtension: String) -> String {
        InlineImageNames.attachmentName(contentID: contentID, fileExtension: fileExtension)
    }

    static func contentID(fromAttachmentName name: String) -> String? {
        InlineImageNames.contentID(fromAttachmentName: name)
    }

    private func applyParagraph(lists: [NSTextList], to out: NSMutableAttributedString, from start: Int) {
        guard !lists.isEmpty, out.length > start, let style = paragraphStyle(lists: lists) else { return }
        out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: start, length: out.length - start))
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
        var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: textColor]
        if let style = paragraphStyle() { attrs[.paragraphStyle] = style }
        var f = marks.contains(.code) ? UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular) : font
        var traits: UIFontDescriptor.SymbolicTraits = []
        if marks.contains(.bold) { traits.insert(.traitBold) }
        if marks.contains(.italic) { traits.insert(.traitItalic) }
        if !traits.isEmpty, let descriptor = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(traits)) {
            f = UIFont(descriptor: descriptor, size: f.pointSize)
        }
        attrs[.font] = f
        if marks.contains(.underline) { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if marks.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let link {
            attrs[.link] = link
            attrs[.foregroundColor] = linkColor
        }
        return attrs
    }

    // MARK: Text to document

    func document(_ text: NSAttributedString) -> RichTextDocument {
        let ns = text.string as NSString
        var paragraphs: [NSRange] = []
        var start = 0
        for i in 0..<ns.length {
            let c = ns.character(at: i)
            if c == 0x0A || c == 0x2029 || c == 0x0D {
                paragraphs.append(NSRange(location: start, length: i - start))
                start = i + 1
            }
        }
        paragraphs.append(NSRange(location: start, length: ns.length - start))

        var blocks: [RichTextDocument.Block] = []
        var quotes: [[RichTextDocument.Block]] = []
        var quotePathNow: [Int] = []
        var openInner: [Int] = []
        var openList: (top: NSTextList, entries: [ListEntry])?
        func emit(_ block: RichTextDocument.Block) {
            if quotes.isEmpty { blocks.append(block) } else { quotes[quotes.count - 1].append(block) }
        }
        func flushList() {
            if let list = openList, !list.entries.isEmpty { emit(Self.listBlock(list.entries[...], depth: 0)) }
            openList = nil
        }
        func closeQuote() {
            guard let inner = quotes.popLast() else { return }
            if !inner.isEmpty { emit(.quote(inner)) }
        }
        func flushQuote() {
            flushList()
            while !quotes.isEmpty { closeQuote() }
        }
        for range in paragraphs {
            // An empty last line has no character of its own: the tail line break above it says what it belongs to
            let attrAt = range.location < text.length ? range.location
                : (text.length > 0 && text.attribute(Self.quoteTailKey, at: text.length - 1, effectiveRange: nil) != nil ? text.length - 1 : -1)
            let style = range.location < text.length ? text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle : nil
            let tailLists = range.location >= text.length && attrAt >= 0
                ? text.attribute(Self.quoteTailKey, at: attrAt, effectiveRange: nil) as? [NSTextList] : nil
            let fullPath = attrAt >= 0 ? Self.quotePath(text.attribute(Self.quoteKey, at: attrAt, effectiveRange: nil)) : []
            let path = fullPath.filter { Self.quoteListDepth($0) == 0 }
            let inner = fullPath.filter { Self.quoteListDepth($0) > 0 }
            if path != quotePathNow {
                flushList()
                var common = 0
                while common < min(path.count, quotePathNow.count), path[common] == quotePathNow[common] { common += 1 }
                while quotes.count > common { closeQuote() }
                while quotes.count < path.count { quotes.append([]) }
                quotePathNow = path
            }
            let lists = style?.textLists ?? tailLists ?? []
            if let top = lists.first {
                let body = Self.droppingMarker(range, in: ns)
                var content = self.blocks(in: text.attributedSubstring(from: body))
                if openList == nil || openList?.top !== top {
                    flushList()
                    openList = (top, [])
                    openInner = []
                }
                // A line without its own marker is a further paragraph of the item above
                let continues = body == range
                if continues, !inner.isEmpty, inner == openInner, let last = openList?.entries.last.map({ (index: openList!.entries.count - 1, lists: $0.lists, content: $0.content) }),
                   last.lists.count == lists.count, zip(last.lists, lists).allSatisfy({ $0 === $1 }) {
                    let merged = Self.merging(last.content, content, into: inner.count)
                    openList?.entries[last.index].content = merged
                } else {
                    for _ in inner { content = [.quote(content)] }
                    openList?.entries.append(ListEntry(lists: lists, content: content, continuesItem: continues))
                    openInner = inner
                }
            } else {
                flushList()
                for block in self.blocks(in: text.attributedSubstring(from: range)) { emit(block) }
            }
        }
        flushQuote()
        flushList()
        if blocks == [.paragraph([])] { blocks = [] }
        return RichTextDocument(blocks: blocks).normalized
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
        let alt = text.attribute(Self.inlineImageAltKey, at: index, effectiveRange: nil) as? String
        let size = (attachment as? InlineImageAttachment)?.size ?? attachment?.bounds.size ?? .zero
        return InlineImageRef(contentID: contentID, width: size.width > 0 ? Int(size.width.rounded()) : nil,
                              height: size.height > 0 ? Int(size.height.rounded()) : nil,
                              alt: alt?.isEmpty == false ? alt : nil)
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
                if let mention = Self.mention(url, runs: runs, marks: marks) {
                    out.append(.mention(mention))
                } else if case .link(let previous, let inner)? = out.last, previous == url {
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

    // A plain "@name" that links to a mailto: address is a mention, as the HTML importer reads it
    static func mention(_ url: URL, runs: [RichTextDocument.Inline], marks: RichTextDocument.Marks) -> Mention? {
        guard marks.isEmpty, url.scheme?.lowercased() == "mailto", runs.count == 1,
              case .text(let label, _) = runs[0], label.hasPrefix("@"), label.count > 1 else { return nil }
        let address = String(url.absoluteString.dropFirst(7))
        let email = address.removingPercentEncoding ?? address
        let name = String(label.dropFirst())
        return Mention(name: name == email ? nil : name, email: email)
    }

    static func marks(_ attrs: [NSAttributedString.Key: Any]) -> RichTextDocument.Marks {
        var marks: RichTextDocument.Marks = []
        if let font = attrs[.font] as? UIFont {
            let traits = font.fontDescriptor.symbolicTraits
            if traits.contains(.traitBold) { marks.insert(.bold) }
            if traits.contains(.traitItalic) { marks.insert(.italic) }
            if traits.contains(.traitMonoSpace) { marks.insert(.code) }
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

    // MARK: Lists

    typealias ListEntry = ComposeListGrouping.Entry<NSTextList>

    static func listBlock(_ entries: ArraySlice<ListEntry>, depth: Int) -> RichTextDocument.Block {
        ComposeListGrouping.block(entries, depth: depth, isOrdered: isOrdered, startingNumber: { $0.startingItemNumber })
    }

    // A fresh list from 1, so the shown number never depends on how TextKit applies startingItemNumber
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
    static func bulletFont(size: CGFloat) -> UIFont { .systemFont(ofSize: size, weight: .black) }

    static func isOrdered(_ list: NSTextList) -> Bool {
        list.markerFormat != .disc && list.markerFormat != .circle && list.markerFormat != .square
            && list.markerFormat != .hyphen && list.markerFormat != .diamond && list.markerFormat != .box
            && list.markerFormat != .check
    }

    static func droppingMarker(_ range: NSRange, in ns: NSString) -> NSRange {
        ComposeListMarkers.droppingMarker(range, in: ns)
    }
}
