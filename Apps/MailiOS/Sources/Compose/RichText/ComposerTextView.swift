import MailFeatures
import MailModel
import MailRender
import UIKit
import UniformTypeIdentifiers

/// The body editor. The attributed text it holds always maps to a `RichTextDocument` through `AttributedBridge`;
/// every edit that does not come from the keyboard goes through `replace(_:with:)` so it is one undo step.
@MainActor
final class ComposerTextView: UITextView, @MainActor NSTextContentStorageDelegate {
    var bridge: AttributedBridge {
        didSet {
            typingAttributes = bridge.typingAttributes
            linkTextAttributes = [.foregroundColor: bridge.linkColor]
            placeholderLabel.font = bridge.font
            placeholderLabel.textColor = bridge.placeholderColor
        }
    }

    var autoListsOn = true
    var isPlainTextMode = false
    var pastedImageSize: InlineImageSize = .pastedDefault

    var onTyped: ((String, Int) -> Void)?
    var onFiles: (([URL]) -> Void)?
    var onInlineImageData: ((Data, String) -> InlineImageRef?)?
    var inlineImageKnown: ((String) -> Bool)?
    var inlineImageProvider: ((InlineImageRef) -> InlineImageContent?)?
    var onPasteCleaned: ((ComposePaste.Report) -> Void)?
    var onReload: (() -> Void)?
    var pasteboard: () -> UIPasteboard = { .general }

    var placeholder = "" {
        didSet {
            placeholderLabel.text = placeholder
            updatePlaceholder()
        }
    }

    private let placeholderLabel = UILabel()

    init(bridge: AttributedBridge) {
        self.bridge = bridge
        super.init(frame: .zero, textContainer: nil)
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func configure() {
        if let content = textLayoutManager?.textContentManager as? NSTextContentStorage {
            // List markers are part of the text; otherwise TextKit 2 draws its own and pushes the item text out of view
            content.includesTextListMarkers = true
            content.delegate = self
        }
        backgroundColor = .clear
        isScrollEnabled = false
        isEditable = true
        isSelectable = true
        allowsEditingTextAttributes = true
        alwaysBounceVertical = false
        textContainerInset = UIEdgeInsets(top: Self.verticalInset, left: 0, bottom: Self.verticalInset, right: 0)
        textContainer.lineFragmentPadding = 0
        dataDetectorTypes = []
        writingToolsBehavior = .none
        typingAttributes = bridge.typingAttributes
        linkTextAttributes = [.foregroundColor: bridge.linkColor]
        accessibilityLabel = String(localized: "Message")
        accessibilityIdentifier = "compose.body"
        placeholderLabel.numberOfLines = 0
        placeholderLabel.font = bridge.font
        placeholderLabel.textColor = bridge.placeholderColor
        placeholderLabel.isAccessibilityElement = false
        addSubview(placeholderLabel)
        updatePlaceholder()
    }

    static let verticalInset: CGFloat = 8

    // MARK: Placeholder and size

    func updatePlaceholder() {
        placeholderLabel.isHidden = textStorage.length > 0 || placeholder.isEmpty
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = max(bounds.width - textContainerInset.left - textContainerInset.right, 1)
        let height = placeholderLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        placeholderLabel.frame = CGRect(x: textContainerInset.left, y: textContainerInset.top, width: width, height: height)
    }

    func contentHeight(forWidth width: CGFloat) -> CGFloat {
        let fitted = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return max(ceil(fitted), ceil(bridge.font.lineHeight) + textContainerInset.top + textContainerInset.bottom)
    }

    /// Scrolls the scroll view around the editor so the caret stays in view while the editor itself grows.
    func revealCaretInEnclosingScrollViews() {
        guard window != nil, let end = selectedTextRange?.end else { return }
        var caret = caretRect(for: end)
        guard caret.width.isFinite, caret.height.isFinite else { return }
        caret.size.width = max(caret.width, 1)
        var view = superview
        while let current = view {
            if let scroll = current as? UIScrollView, scroll !== self {
                let rect = convert(caret.insetBy(dx: 0, dy: -bridge.font.lineHeight), to: scroll)
                scroll.scrollRectToVisible(rect, animated: false)
            }
            view = current.superview
        }
    }

    // MARK: Typing

    override func insertText(_ text: String) {
        if text == "\n", markedTextRange == nil, autoListReturn() { return }
        super.insertText(text)
        guard markedTextRange == nil else { return }
        if text == " " { autoListAfterSpace() }
        onTyped?(self.text, selectedRange.location)
    }

    override func deleteBackward() {
        if autoListBackspace() { return }
        super.deleteBackward()
    }

    override var keyCommands: [UIKeyCommand]? {
        let tab = UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(tabKey))
        let backtab = UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(backtabKey))
        tab.wantsPriorityOverSystemBehavior = true
        backtab.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [tab, backtab]
    }

    @objc private func tabKey() {
        if autoListTab(outdent: false) { return }
        insertText("\t")
    }

    @objc private func backtabKey() {
        _ = autoListTab(outdent: true)
    }

    // MARK: Edits

    private final class Snapshot: @unchecked Sendable {
        let text: NSAttributedString
        init(_ text: NSAttributedString) { self.text = text }
    }

    /// The one way text changes other than by typing: one undoable step that reports the change like typing does.
    func replace(_ range: NSRange, with text: NSAttributedString, selection: NSRange? = nil, notify: Bool = true) {
        guard range.location != NSNotFound, range.location >= 0, NSMaxRange(range) <= textStorage.length else { return }
        let old = Snapshot(textStorage.attributedSubstring(from: range))
        let before = selectedRange
        let placed = NSRange(location: range.location, length: text.length)
        undoManager?.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated { view.replace(placed, with: old.text, selection: before) }
        }
        textStorage.beginEditing()
        textStorage.replaceCharacters(in: range, with: text)
        textStorage.endEditing()
        selectedRange = selection ?? NSRange(location: range.location + text.length, length: 0)
        didEditProgrammatically(notify: notify)
    }

    func didEditProgrammatically(notify: Bool = true) {
        updatePlaceholder()
        invalidateIntrinsicContentSize()
        if notify { delegate?.textViewDidChange?(self) }
    }

    var fullRange: NSRange { NSRange(location: 0, length: textStorage.length) }

    func replaceText(in range: NSRange, with string: String) -> Bool {
        guard range.location != NSNotFound, range.location >= 0, NSMaxRange(range) <= textStorage.length else { return false }
        undoManager?.beginUndoGrouping()
        replace(range, with: NSAttributedString(string: string, attributes: bridge.typingAttributes))
        undoManager?.endUndoGrouping()
        selectedRange = NSRange(location: range.location, length: (string as NSString).length)
        typingAttributes = bridge.typingAttributes
        return true
    }

    /// Formatted text, such as a bulleted list, as one undoable edit; returns where it went and selects it.
    func replaceText(in range: NSRange, with document: RichTextDocument) -> NSRange? {
        guard range.location != NSNotFound, range.location >= 0, NSMaxRange(range) <= textStorage.length else { return nil }
        let sized = sizingNewImages(document)
        let body = NSMutableAttributedString(attributedString: bridge.attributedString(sized, images: { inlineImageProvider?($0) }))
        guard body.length > 0 else { return nil }
        // A list or quote cannot start in the middle of a line: its first paragraph takes the style of the line it joins
        let ns = textStorage.string as NSString
        if range.location > 0, ns.character(at: range.location - 1) != 0x0A, let first = sized.blocks.first, !Self.isParagraph(first) {
            body.insert(NSAttributedString(string: "\n", attributes: bridge.typingAttributes), at: 0)
        }
        if NSMaxRange(range) < ns.length, ns.character(at: NSMaxRange(range)) != 0x0A, let last = sized.blocks.last, !Self.isParagraph(last) {
            body.append(NSAttributedString(string: "\n", attributes: bridge.typingAttributes))
        }
        undoManager?.beginUndoGrouping()
        replace(range, with: body)
        undoManager?.endUndoGrouping()
        let placed = NSRange(location: range.location, length: body.length)
        selectedRange = placed
        typingAttributes = bridge.typingAttributes
        return placed
    }

    @discardableResult
    func insert(_ insertion: ComposeSession.SnippetInsertion) -> [String] {
        let body = NSMutableAttributedString(attributedString: bridge.attributedString(insertion.document,
                                                                                       images: { inlineImageProvider?($0) }))
        let replacements = SnippetExpander.replacements(in: body.string, variables: insertion.snippet.variables,
                                                        context: insertion.context)
        for r in replacements.reversed() {
            let range = NSRange(location: r.range.lowerBound, length: r.range.count)
            let attrs = range.location < body.length ? body.attributes(at: range.location, effectiveRange: nil)
                                                     : bridge.typingAttributes
            body.replaceCharacters(in: range, with: NSAttributedString(string: r.text, attributes: attrs))
        }
        var unresolved: [(NSRange, String)] = []
        var delta = 0
        for r in replacements {
            let length = (r.text as NSString).length
            if !r.isResolved, let name = r.name {
                unresolved.append((NSRange(location: r.range.lowerBound + delta, length: length), name))
            }
            delta += length - r.range.count
        }
        let total = textStorage.length
        var target = insertion.range.map { NSRange(location: $0.lowerBound, length: $0.count) } ?? selectedRange
        target.location = min(target.location, total)
        target.length = min(target.length, total - target.location)
        replace(target, with: body)
        if let first = unresolved.first {
            selectedRange = NSRange(location: target.location + first.0.location, length: first.0.length)
        } else {
            selectedRange = NSRange(location: target.location + body.length, length: 0)
        }
        typingAttributes = bridge.typingAttributes
        return unresolved.map(\.1)
    }

    /// Puts a whole document in. The first load starts a fresh undo history; a later one is itself an undo step.
    func load(_ document: RichTextDocument, keepingUndo: Bool = false) {
        let text = bridge.attributedString(document, images: { inlineImageProvider?($0) })
        if keepingUndo, textStorage.length > 0 || text.length > 0 {
            replace(fullRange, with: text, selection: NSRange(location: text.length, length: 0), notify: false)
        } else {
            textStorage.setAttributedString(text)
            undoManager?.removeAllActions(withTarget: self)
            selectedRange = NSRange(location: text.length, length: 0)
            didEditProgrammatically(notify: false)
        }
        typingAttributes = bridge.typingAttributes
        onReload?()
    }

    var document: RichTextDocument {
        bridge.document(textStorage)
    }

    // MARK: Attribute hygiene

    static var structuralKeys: [NSAttributedString.Key] {
        [.paragraphStyle, AttributedBridge.quoteKey, AttributedBridge.quoteTailKey, .attachment, AttributedBridge.inlineImageKey,
         AttributedBridge.inlineImageAltKey]
    }

    /// Keeps only what the document can hold: marks and links. The system Format panel, dictation and pasted rich
    /// text can add sizes, colours and fonts, and what is shown must equal what is sent.
    func normalizeAttributes() {
        guard markedTextRange == nil, textStorage.length > 0 else { return }
        let ns = textStorage.string as NSString
        let scope = ns.paragraphRange(for: NSRange(location: min(selectedRange.location, ns.length), length: 0))
        normalizeAttributes(in: scope)
    }

    func normalizeAttributes(in scope: NSRange) {
        guard scope.length > 0, NSMaxRange(scope) <= textStorage.length else { return }
        var fixes: [(NSRange, [NSAttributedString.Key: Any])] = []
        textStorage.enumerateAttributes(in: scope) { attrs, range, _ in
            guard attrs[.attachment] == nil else { return }
            var clean = bridge.attributes(AttributedBridge.marks(attrs), link: AttributedBridge.link(attrs[.link]))
            for key in Self.structuralKeys { if let value = attrs[key] { clean[key] = value } }
            if !(attrs as NSDictionary).isEqual(to: clean) { fixes.append((range, clean)) }
        }
        guard !fixes.isEmpty else { return }
        let selection = selectedRange
        textStorage.beginEditing()
        for (range, clean) in fixes { textStorage.setAttributes(clean, range: range) }
        textStorage.endEditing()
        selectedRange = selection
    }

    // MARK: Format state and commands

    var formatState: ComposeFormatState {
        let range = selectedRange
        let attrs: [NSAttributedString.Key: Any]
        if range.length > 0, range.location < textStorage.length {
            attrs = textStorage.attributes(at: range.location, effectiveRange: nil)
        } else {
            attrs = typingAttributes
        }
        let lists = (attrs[.paragraphStyle] as? NSParagraphStyle)?.textLists ?? []
        let list: ComposeFormatState.ListKind? = lists.first.map { AttributedBridge.isOrdered($0) ? .numbered : .bullet }
        return ComposeFormatState(marks: AttributedBridge.marks(attrs), isLink: AttributedBridge.link(attrs[.link]) != nil,
                                  list: list, isQuote: attrs[AttributedBridge.quoteKey] != nil, hasSelection: range.length > 0)
    }

    /// The URL of the link under the selection or caret, which the link dialog shows first.
    var currentLink: URL? {
        let range = selectedRange
        guard range.location < textStorage.length else { return nil }
        return AttributedBridge.link(textStorage.attribute(.link, at: range.location, effectiveRange: nil))
    }

    func apply(_ command: ComposeFormatCommand) {
        switch command {
        case .bold: toggle(.bold)
        case .italic: toggle(.italic)
        case .underline: toggle(.underline)
        case .strikethrough: toggle(.strikethrough)
        case .link: break
        case .bulletList: toggleList(ordered: false)
        case .numberedList: toggleList(ordered: true)
        case .quote: toggleQuote()
        case .clearFormatting: clearFormatting()
        }
    }

    func toggle(_ mark: RichTextDocument.Marks) {
        let range = selectedRange
        let reference = range.length > 0 && range.location < textStorage.length
            ? textStorage.attributes(at: range.location, effectiveRange: nil) : typingAttributes
        let on = !AttributedBridge.marks(reference).contains(mark)
        guard range.length > 0 else {
            typingAttributes = Self.setting(mark, on, in: typingAttributes, bridge: bridge)
            return
        }
        restyle(range) { attrs in Self.setting(mark, on, in: attrs, bridge: bridge) }
    }

    static func setting(_ mark: RichTextDocument.Marks, _ on: Bool, in attrs: [NSAttributedString.Key: Any],
                        bridge: AttributedBridge) -> [NSAttributedString.Key: Any] {
        var marks = AttributedBridge.marks(attrs)
        if on { marks.insert(mark) } else { marks.remove(mark) }
        var out = bridge.attributes(marks, link: AttributedBridge.link(attrs[.link]))
        for key in structuralKeys { if let value = attrs[key] { out[key] = value } }
        return out
    }

    /// Rewrites the attributes of each run in `range` as one undoable step; the text stays as it is.
    private func restyle(_ range: NSRange, _ transform: ([NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any]) {
        guard range.length > 0, NSMaxRange(range) <= textStorage.length else { return }
        let styled = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: range))
        styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attrs, sub, _ in
            styled.setAttributes(transform(attrs), range: sub)
        }
        replace(range, with: styled, selection: range)
    }

    func clearFormatting() {
        let range = selectedRange
        guard range.length > 0 else {
            typingAttributes = bridge.typingAttributes
            return
        }
        restyle(range) { attrs in
            var plain = bridge.attributes([], link: AttributedBridge.link(attrs[.link]))
            for key in Self.structuralKeys { if let value = attrs[key] { plain[key] = value } }
            return plain
        }
    }

    /// Links the selection, or removes the link when `url` is nil. With no selection, a link under the caret is
    /// changed, and otherwise the address itself is inserted as a link.
    func setLink(_ url: URL?) {
        var range = selectedRange
        if range.length == 0 {
            var run = NSRange(location: 0, length: 0)
            if range.location < textStorage.length,
               textStorage.attribute(.link, at: range.location, longestEffectiveRange: &run,
                                     in: NSRange(location: 0, length: textStorage.length)) != nil {
                range = run
            } else if let url {
                let label = NSAttributedString(string: url.absoluteString, attributes: bridge.attributes([], link: url))
                replace(range, with: label)
                typingAttributes = bridge.typingAttributes
                return
            } else {
                return
            }
        }
        restyle(range) { attrs in
            var out = bridge.attributes(AttributedBridge.marks(attrs), link: url)
            for key in Self.structuralKeys { if let value = attrs[key] { out[key] = value } }
            return out
        }
    }

    // MARK: Paragraph structure

    private func paragraphRanges(in paragraphs: NSRange) -> [NSRange] {
        var ranges: [NSRange] = []
        (textStorage.string as NSString).enumerateSubstrings(in: paragraphs, options: [.byParagraphs, .substringNotRequired]) { _, range, _, _ in
            ranges.append(range)
        }
        return ranges.isEmpty ? [NSRange(location: paragraphs.location, length: 0)] : ranges
    }

    private func paragraphStyle(at location: Int, in text: NSAttributedString) -> NSParagraphStyle? {
        location < text.length ? text.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle : nil
    }

    private func isQuoted(at location: Int, in text: NSAttributedString) -> Bool {
        location < text.length && text.attribute(AttributedBridge.quoteKey, at: location, effectiveRange: nil) != nil
    }

    func toggleList(ordered: Bool) {
        let ns = textStorage.string as NSString
        let paragraphs = ns.paragraphRange(for: selectedRange)
        let ranges = paragraphRanges(in: paragraphs)
        let first = paragraphStyle(at: ranges[0].location, in: textStorage)
        let removing = first?.textLists.first.map { AttributedBridge.isOrdered($0) == ordered } ?? false
        let list = NSTextList(markerFormat: AttributedBridge.markerFormat(ordered: ordered, depth: 0), options: 0)
        let work = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: paragraphs))
        let base = paragraphs.location
        for (index, absolute) in ranges.enumerated().reversed() {
            let range = NSRange(location: absolute.location - base, length: absolute.length)
            if !(paragraphStyle(at: range.location, in: work)?.textLists.isEmpty ?? true) {
                let marker = AttributedBridge.droppingMarker(range, in: work.string as NSString)
                work.deleteCharacters(in: NSRange(location: range.location, length: marker.location - range.location))
            }
            let quoted = isQuoted(at: range.location, in: work)
            if !removing {
                var attrs = bridge.typingAttributes
                if quoted { attrs[AttributedBridge.quoteKey] = true }
                work.insert(NSAttributedString(string: AttributedBridge.marker(list, number: index + 1), attributes: attrs),
                            at: range.location)
            }
            let style = bridge.paragraphStyle(lists: removing ? [] : [list], quoted: quoted) ?? NSMutableParagraphStyle()
            let paragraph = (work.string as NSString).paragraphRange(for: NSRange(location: range.location, length: 0))
            work.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
        let endsInBreak = work.length > 0 && (work.string as NSString).character(at: work.length - 1) == 0x0A
        let caret = NSRange(location: paragraphs.location + work.length - (endsInBreak ? 1 : 0), length: 0)
        let quoted = isQuoted(at: 0, in: work)
        replace(paragraphs, with: work,
                selection: selectedRange.length == 0 ? caret : NSRange(location: paragraphs.location, length: work.length))
        typingAttributes = listTypingAttributes(bridge.paragraphStyle(lists: removing ? [] : [list], quoted: quoted),
                                                quoted: quoted)
    }

    static let maxListDepth = 6

    func changeListLevel(outdent: Bool) {
        let ns = textStorage.string as NSString
        let paragraphs = ns.paragraphRange(for: selectedRange)
        let ranges = paragraphRanges(in: paragraphs)
        func lists(at location: Int) -> [NSTextList] {
            paragraphStyle(at: location, in: textStorage)?.textLists ?? []
        }
        func paragraphBefore(_ location: Int) -> Int? {
            location > 0 ? ns.paragraphRange(for: NSRange(location: location - 1, length: 0)).location : nil
        }
        var previous = paragraphBefore(paragraphs.location).map(lists(at:)) ?? []
        var plan: [(range: NSRange, lists: [NSTextList])] = []
        for range in ranges {
            let current = lists(at: range.location)
            var next: [NSTextList]?
            if !current.isEmpty {
                if outdent {
                    if current.count > 1 { next = Array(current.dropLast()) }
                } else if current.count < Self.maxListDepth, previous.count >= current.count,
                          zip(previous, current).allSatisfy({ $0 === $1 }) {
                    next = previous.count > current.count
                        ? Array(previous.prefix(current.count + 1))
                        : current + [NSTextList(markerFormat: AttributedBridge.markerFormat(
                            ordered: AttributedBridge.isOrdered(current[current.count - 1]), depth: current.count), options: 0)]
                }
            }
            if let next { plan.append((range, next)) }
            previous = next ?? current
        }
        guard !plan.isEmpty else { return }
        var planned: [Int: [NSTextList]] = [:]
        for item in plan { planned[item.range.location] = item.lists }
        func number(_ location: Int, in levels: [NSTextList]) -> Int {
            var count = 1
            var at = location
            while let before = paragraphBefore(at) {
                let l = planned[before] ?? lists(at: before)
                guard l.count >= levels.count, zip(l, levels).allSatisfy({ $0 === $1 }) else { break }
                if l.count == levels.count { count += 1 }
                at = before
            }
            return count
        }
        let markers = plan.map { item in
            let list = item.lists[item.lists.count - 1]
            return AttributedBridge.marker(list, number: number(item.range.location, in: item.lists) + list.startingItemNumber - 1)
        }
        let selection = selectedRange
        let work = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: paragraphs))
        let base = paragraphs.location
        var shift = 0
        for (item, marker) in zip(plan, markers).reversed() {
            let range = NSRange(location: item.range.location - base, length: item.range.length)
            let quoted = isQuoted(at: range.location, in: work)
            let text = AttributedBridge.droppingMarker(range, in: work.string as NSString)
            var attrs = bridge.typingAttributes
            if quoted { attrs[AttributedBridge.quoteKey] = true }
            work.replaceCharacters(in: NSRange(location: range.location, length: text.location - range.location),
                                   with: NSAttributedString(string: marker, attributes: attrs))
            if item.range.location < selection.location {
                shift += (marker as NSString).length - (text.location - range.location)
            }
            let style = bridge.paragraphStyle(lists: item.lists, quoted: quoted) ?? NSMutableParagraphStyle()
            let paragraph = (work.string as NSString).paragraphRange(for: NSRange(location: range.location, length: 0))
            work.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
        replace(paragraphs, with: work, selection: NSRange(location: max(0, selection.location + shift), length: selection.length))
    }

    func toggleQuote() {
        let ns = textStorage.string as NSString
        let paragraphs = ns.paragraphRange(for: selectedRange)
        let quoting = !isQuoted(at: paragraphs.location, in: textStorage)
        guard paragraphs.length > 0 else {
            if quoting {
                typingAttributes[AttributedBridge.quoteKey] = true
                typingAttributes[.paragraphStyle] = bridge.paragraphStyle(quoted: true)
            } else {
                typingAttributes = bridge.typingAttributes
            }
            return
        }
        let work = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: paragraphs))
        (work.string as NSString).enumerateSubstrings(in: NSRange(location: 0, length: work.length),
                                                      options: [.byParagraphs, .substringNotRequired]) { _, _, enclosing, _ in
            let lists = self.paragraphStyle(at: enclosing.location, in: work)?.textLists ?? []
            if quoting {
                work.addAttribute(AttributedBridge.quoteKey, value: true, range: enclosing)
            } else {
                work.removeAttribute(AttributedBridge.quoteKey, range: enclosing)
            }
            let style = self.bridge.paragraphStyle(lists: lists, quoted: quoting) ?? NSMutableParagraphStyle()
            work.addAttribute(.paragraphStyle, value: style, range: enclosing)
        }
        replace(paragraphs, with: work, selection: selectedRange)
        // The selection did not move, so UIKit keeps the old typing attributes: the caret's line is now (un)quoted
        let lists = paragraphStyle(at: min(selectedRange.location, max(0, textStorage.length - 1)), in: textStorage)?.textLists ?? []
        if quoting { typingAttributes[AttributedBridge.quoteKey] = true } else { typingAttributes[AttributedBridge.quoteKey] = nil }
        typingAttributes[.paragraphStyle] = bridge.paragraphStyle(lists: lists, quoted: quoting) ?? bridge.typingAttributes[.paragraphStyle]
    }

    func listTypingAttributes(_ style: NSParagraphStyle?, quoted: Bool) -> [NSAttributedString.Key: Any] {
        var attrs = bridge.typingAttributes
        if let style { attrs[.paragraphStyle] = style }
        if quoted { attrs[AttributedBridge.quoteKey] = true }
        return attrs
    }

    // MARK: Pictures

    /// The width presets are measured against, after the reader's own cap
    var imageColumn: CGFloat {
        let padding = textContainer.lineFragmentPadding
        let shown = bounds.width - textContainerInset.left - textContainerInset.right
        return InlineImageSizing.column((shown - padding * 2) * bridge.maxImageFraction)
    }

    func sizingNewImages(_ document: RichTextDocument) -> RichTextDocument {
        let column = imageColumn
        return document.mappingImages { ref in
            guard ref.size == nil, let image = inlineImageProvider?(ref)?.image,
                  let natural = AttributedBridge.naturalSize(image) else { return ref }
            return ref.sized(pastedImageSize.size(natural: natural, column: column))
        }
    }

    /// Puts a picture or pasted rich content at the selection.
    func insertPasted(_ document: RichTextDocument) {
        let sized = sizingNewImages(document)
        let piece = NSMutableAttributedString(attributedString: bridge.attributedString(sized, images: { inlineImageProvider?($0) }))
        guard piece.length > 0 else { return }
        let range = selectedRange
        let ns = textStorage.string as NSString
        let startsMidLine = range.location > 0 && range.location <= ns.length && ns.character(at: range.location - 1) != 0x0A
        let endsMidLine = NSMaxRange(range) < ns.length && ns.character(at: NSMaxRange(range)) != 0x0A
        if startsMidLine, let first = sized.blocks.first, !Self.isParagraph(first) {
            piece.insert(NSAttributedString(string: "\n", attributes: bridge.typingAttributes), at: 0)
        }
        if endsMidLine, let last = sized.blocks.last, !Self.isParagraph(last) {
            piece.append(NSAttributedString(string: "\n", attributes: bridge.typingAttributes))
        }
        replace(range, with: piece)
        typingAttributes = bridge.typingAttributes
    }

    static func isParagraph(_ block: RichTextDocument.Block) -> Bool {
        if case .paragraph = block { return true }
        return false
    }

    // MARK: Paste

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return pasteboard().hasStrings || pasteboard().hasImages || pasteboard().hasURLs }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let board = pasteboard()
        if linkSelection(from: board) { return }
        if readHTML(from: board) || readRichText(from: board) || readImage(from: board) || readPlainText(from: board) { return }
        super.paste(sender)
    }

    func linkSelection(from board: UIPasteboard) -> Bool {
        let range = selectedRange
        guard range.length > 0, NSMaxRange(range) <= textStorage.length, let raw = board.string,
              let url = ComposePaste.linkURL(fromPastedText: raw) else { return false }
        var hasAttachment = false
        textStorage.enumerateAttribute(.attachment, in: range) { value, _, stop in
            if value != nil { hasAttachment = true; stop.pointee = true }
        }
        guard !hasAttachment else { return false }
        setLink(url)
        return true
    }

    func readHTML(from board: UIPasteboard) -> Bool {
        guard let data = board.data(forPasteboardType: UTType.html.identifier),
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else { return false }
        let pasted = ComposePaste.document(fromHTML: html)
        guard !pasted.document.blocks.isEmpty else { return false }
        insertPasted(pasted.document)
        onPasteCleaned?(pasted.report)
        return true
    }

    func readRichText(from board: UIPasteboard) -> Bool {
        guard let data = board.data(forPasteboardType: UTType.rtf.identifier),
              let read = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                                 documentAttributes: nil) else { return false }
        let marked = NSMutableAttributedString(attributedString: read)
        var report = ComposePaste.Report()
        // A picture inside rich text has no file to attach, so it is left out and the writer is told
        marked.enumerateAttribute(.attachment, in: NSRange(location: 0, length: marked.length), options: [.reverse]) { value, range, _ in
            guard value != nil else { return }
            marked.deleteCharacters(in: range)
            report.droppedImages += 1
        }
        let cleaned = ComposePaste.clean(bridge.document(marked))
        guard !cleaned.document.blocks.isEmpty else { return false }
        insertPasted(cleaned.document)
        onPasteCleaned?(report + cleaned.report)
        return true
    }

    func readImage(from board: UIPasteboard) -> Bool {
        guard board.hasImages, let image = board.image, let picture = PhotoImport.prepare(image: image),
              let ref = onInlineImageData?(picture.data, picture.fileExtension) else { return false }
        insertPasted(RichTextDocument(blocks: [.image(ref)]))
        return true
    }

    func readPlainText(from board: UIPasteboard) -> Bool {
        guard let raw = board.string else { return false }
        let text = ComposePaste.plainText(raw)
        guard !text.isEmpty else { return false }
        var attrs = bridge.attributes(AttributedBridge.marks(typingAttributes), link: nil)
        if let style = typingAttributes[.paragraphStyle] { attrs[.paragraphStyle] = style }
        if typingAttributes[AttributedBridge.quoteKey] != nil { attrs[AttributedBridge.quoteKey] = true }
        replace(selectedRange, with: NSAttributedString(string: text, attributes: attrs))
        return true
    }
}
