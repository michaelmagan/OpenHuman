import AppKit
import MailFeatures
import MailRender

extension ComposerTextView {
    struct ListLine {
        let paragraph: NSRange
        let line: NSRange
        // Where the text starts, after every marker
        let content: Int
        let lists: [NSTextList]
        // For each quote around the line, outermost first, how many of its lists enclose that quote
        let quotes: [Int]
        // How many of its innermost lists start an item on this line; a later paragraph of an item has none
        let markers: Int
        // The marker of its innermost list, or an empty range at the text when it has none
        let innermostMarker: NSRange

        var quoted: Bool { !quotes.isEmpty }
        var hasMarker: Bool { markers > 0 }
    }

    var autoListsOn: Bool { textFlags?.autoLists ?? true }

    // `atEnd` stands in for the attributes of an empty last line, which has no character to carry them
    func listLine(at location: Int, atEnd: [NSAttributedString.Key: Any]? = nil) -> ListLine? {
        guard let storage = textStorage else { return nil }
        let ns = storage.string as NSString
        let paragraph = ns.paragraphRange(for: NSRange(location: min(max(location, 0), ns.length), length: 0))
        var line = paragraph
        while line.length > 0, Self.isParagraphBreak(ns.character(at: NSMaxRange(line) - 1)) { line.length -= 1 }
        let attrs = line.location < storage.length
            ? storage.attributes(at: line.location, effectiveRange: nil) : atEnd ?? [:]
        let style = attrs[.paragraphStyle] as? NSParagraphStyle
        let lists = style?.textLists ?? []
        let quotes = Self.quotes(in: attrs, lists: lists.count)
        guard !lists.isEmpty else {
            return ListLine(paragraph: paragraph, line: line, content: line.location, lists: [], quotes: quotes, markers: 0,
                            innermostMarker: NSRange(location: line.location, length: 0))
        }
        let hangs = style.map { $0.firstLineHeadIndent < $0.headIndent } ?? false
        let found = AttributedBridge.markers(line, in: ns, lists: lists, hangs: hangs)
        var innermost = NSRange(location: found.content.location, length: 0)
        if found.count > 0 {
            var rest = line
            for _ in 1..<found.count { rest = AttributedBridge.droppingMarker(rest, in: ns) }
            innermost = NSRange(location: rest.location, length: found.content.location - rest.location)
        }
        return ListLine(paragraph: paragraph, line: line, content: found.content.location, lists: lists, quotes: quotes,
                        markers: found.count, innermostMarker: innermost)
    }

    // The quotes the bridge reads from these attributes, each with the number of lists that enclose it
    static func quotes(in attrs: [NSAttributedString.Key: Any], lists: Int) -> [Int] {
        let depth = AttributedBridge.quoteDepth(attrs[AttributedBridge.quoteKey])
        return AttributedBridge.quoteListDepths(attrs[AttributedBridge.quoteListDepthsKey], depth: depth, lists: lists)
    }

    static let paragraphKeyNames: [NSAttributedString.Key] = [.paragraphStyle, AttributedBridge.quoteKey,
                                                              AttributedBridge.quoteListDepthsKey]

    // A paragraph's style and quote marker for these lists and quotes. A quote that sat inside a list that is gone now
    // sits inside the ones left.
    func paragraphKeys(lists: [NSTextList], quotes: [Int], continuation: Bool = false) -> [NSAttributedString.Key: Any] {
        let nesting = AttributedBridge.Nesting(lists: lists, quotes: quotes.map { min(max($0, 0), lists.count) })
        var keys = bridge.paragraphAttributes(nesting, continuation: continuation)
        if keys[.paragraphStyle] == nil {
            keys[.paragraphStyle] = bridge.paragraphStyle(quoteDepth: 0) ?? NSMutableParagraphStyle()
        }
        return keys
    }

    // The paragraph keys as they are on the character at `location`
    static func paragraphKeys(of attrs: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var keys: [NSAttributedString.Key: Any] = [:]
        for key in paragraphKeyNames { if let value = attrs[key] { keys[key] = value } }
        return keys
    }

    // Gives `range` exactly these paragraph keys: a quote key they leave out is taken away
    static func setParagraph(_ keys: [NSAttributedString.Key: Any], in text: NSMutableAttributedString, range: NSRange) {
        guard range.length > 0, NSMaxRange(range) <= text.length else { return }
        for key in paragraphKeyNames {
            if let value = keys[key] {
                text.addAttribute(key, value: value, range: range)
            } else {
                text.removeAttribute(key, range: range)
            }
        }
    }

    // Plain typing attributes, or those of `source` without its link, in a paragraph with these keys
    func typing(_ keys: [NSAttributedString.Key: Any],
                marks source: [NSAttributedString.Key: Any]? = nil) -> [NSAttributedString.Key: Any] {
        var attrs = source.map { bridge.attributes(AttributedBridge.marks($0), link: nil) } ?? bridge.typingAttributes
        attrs.merge(keys) { $1 }
        return attrs
    }

    static func isParagraphBreak(_ c: unichar) -> Bool { c == 0x0A || c == 0x0D || c == 0x2029 }

    func autoListAfterSpace() {
        guard autoListsOn, !isPlainTextMode, let storage = textStorage else { return }
        let selection = selectedRange()
        guard selection.length == 0, let info = listLine(at: selection.location), info.lists.isEmpty, !info.quoted else {
            return
        }
        let text = (storage.string as NSString).substring(with: info.line)
        guard let trigger = AutoList.trigger(line: text, caret: selection.location - info.line.location, isQuoted: info.quoted,
                                             isSignature: false) else { return }
        let format = AttributedBridge.markerFormat(ordered: trigger.isOrdered, depth: 0)
        let list = NSTextList(markerFormat: format, options: 0)
        list.startingItemNumber = trigger.start
        let style = bridge.paragraphStyle(lists: [list]) ?? NSMutableParagraphStyle()
        let marker = AttributedBridge.marker(list, number: trigger.start)
        let replacement = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: info.paragraph))
        replacement.replaceCharacters(in: NSRange(location: 0, length: trigger.length),
                                      with: NSAttributedString(string: marker, attributes: bridge.typingAttributes))
        replacement.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: replacement.length))
        startUndoStep()
        guard applyListEdit(info.paragraph, replacement, caret: info.line.location + (marker as NSString).length) else { return }
        typingAttributes = typing([.paragraphStyle: style])
    }

    // Ends the open undo group and opens the next for its owner to close, so the conversion is its own Undo step
    func startUndoStep() {
        guard let manager = undoManager, manager.groupingLevel == 1, !manager.isUndoing, !manager.isRedoing else { return }
        manager.endUndoGrouping()
        manager.beginUndoGrouping()
    }

    func autoListReturn() -> Bool {
        guard autoListsOn, !hasMarkedText(), let storage = textStorage else { return false }
        let selection = selectedRange()
        guard selection.length == 0, let info = listLine(at: selection.location) else { return false }
        if isPlainTextMode {
            let text = (storage.string as NSString).substring(with: info.line)
            let signature = AutoList.isInSignature(storage.string, lineStart: info.line.location)
            guard let edit = AutoList.plainReturn(line: text, caret: selection.location - info.line.location,
                                                  isQuoted: AutoList.isQuotedLine(text), isSignature: signature)
            else { return false }
            return applyPlainListEdit(edit, info: info)
        }
        guard let level = info.lists.last, selection.location >= info.content else { return false }
        let content = (storage.string as NSString).substring(with: NSRange(location: info.content,
                                                                           length: NSMaxRange(info.line) - info.content))
        if content.trimmingCharacters(in: .whitespaces).isEmpty {
            if info.lists.count > 1 {
                changeListLevel(outdent: true)
                return true
            }
            return removeListMarker(info)
        }
        let number = itemNumber(info)
        // The new item hangs its marker even when the line it splits is a later paragraph of an item, which does not
        let current = Self.paragraphKeys(of: storage.attributes(at: info.line.location, effectiveRange: nil))
        let keys = info.hasMarker ? current : paragraphKeys(lists: info.lists, quotes: info.quotes)
        // The line break still ends the line it splits, so it keeps that line's paragraph
        let insertion = NSMutableAttributedString(string: "\n", attributes: typing(current))
        insertion.append(NSAttributedString(string: AttributedBridge.marker(level, number: number + 1),
                                            attributes: typing(keys)))
        let followers = AttributedBridge.isOrdered(level) ? siblings(after: info) : []
        let end = max(followers.last.map { NSMaxRange($0.paragraph) } ?? 0, NSMaxRange(info.paragraph))
        let affected = NSRange(location: selection.location, length: end - selection.location)
        let replacement = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: affected))
        for (offset, follower) in followers.enumerated().reversed() {
            renumber(follower, list: level, number: number + 2 + offset, in: replacement, base: affected.location)
        }
        // The rest of the line moves into the new item and takes its paragraph
        Self.setParagraph(keys, in: replacement,
                          range: NSRange(location: 0, length: NSMaxRange(info.paragraph) - affected.location))
        replacement.insert(insertion, at: 0)
        return applyListEdit(affected, replacement, caret: selection.location + insertion.length)
    }

    func autoListBackspace() -> Bool {
        guard autoListsOn, !hasMarkedText(), let storage = textStorage else { return false }
        let selection = selectedRange()
        guard selection.length == 0, let info = listLine(at: selection.location) else { return false }
        if isPlainTextMode {
            let text = (storage.string as NSString).substring(with: info.line)
            guard let edit = AutoList.plainBackspace(line: text, caret: selection.location - info.line.location,
                                                     isQuoted: AutoList.isQuotedLine(text),
                                                     isSignature: AutoList.isInSignature(storage.string,
                                                                                         lineStart: info.line.location))
            else { return false }
            return applyPlainListEdit(edit, info: info)
        }
        guard !info.lists.isEmpty, info.hasMarker, selection.location == info.content else { return false }
        if info.lists.count > 1 {
            changeListLevel(outdent: true)
            return true
        }
        return removeListMarker(info)
    }

    func autoListTab(outdent: Bool) -> Bool {
        guard autoListsOn, !hasMarkedText(), let storage = textStorage else { return false }
        let selection = selectedRange()
        guard let info = listLine(at: selection.location) else { return false }
        if isPlainTextMode {
            guard selection.length == 0 else { return false }
            let text = (storage.string as NSString).substring(with: info.line)
            guard let edit = AutoList.plainTab(line: text, caret: selection.location - info.line.location, outdent: outdent,
                                               isQuoted: AutoList.isQuotedLine(text),
                                               isSignature: AutoList.isInSignature(storage.string, lineStart: info.line.location))
            else { return false }
            return applyPlainListEdit(edit, info: info)
        }
        guard !info.lists.isEmpty else { return false }
        if !outdent, selection.length == 0, selection.location != info.content { return false }
        changeListLevel(outdent: outdent)
        return true
    }

    // The empty line after a final newline takes the previous character's style, which would make it a list item
    func keepTheLastEmptyLineOutOfLists() {
        guard autoListsOn, !hasMarkedText(), let storage = textStorage, storage.length > 0 else { return }
        let selection = selectedRange()
        guard selection.length == 0, selection.location == storage.length,
              // Runs on every caret move: `mutableString` reads one character without copying the whole text
              Self.isParagraphBreak(storage.mutableString.character(at: storage.length - 1)),
              let style = typingAttributes[.paragraphStyle] as? NSParagraphStyle, !style.textLists.isEmpty else { return }
        typingAttributes = typing(paragraphKeys(lists: [], quotes: Self.quotes(in: typingAttributes,
                                                                                lists: style.textLists.count)))
    }

    func removeListMarker(_ info: ListLine) -> Bool {
        guard let storage = textStorage, let level = info.lists.last else { return false }
        let followers = AttributedBridge.isOrdered(level) ? siblings(after: info) : []
        let end = followers.last.map { NSMaxRange($0.paragraph) } ?? NSMaxRange(info.paragraph)
        let affected = NSRange(location: info.paragraph.location, length: end - info.paragraph.location)
        let replacement = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: affected))
        for (offset, follower) in followers.enumerated().reversed() {
            renumber(follower, list: level, number: level.startingItemNumber + offset, in: replacement,
                     base: affected.location)
        }
        let keys = paragraphKeys(lists: [], quotes: info.quotes)
        Self.setParagraph(keys, in: replacement, range: NSRange(location: 0, length: info.paragraph.length))
        replacement.deleteCharacters(in: NSRange(location: 0, length: info.content - info.line.location))
        guard applyListEdit(affected, replacement, caret: info.line.location) else { return false }
        typingAttributes = typing(keys)
        return true
    }

    func itemNumber(_ info: ListLine) -> Int {
        guard let storage = textStorage, let level = info.lists.last else { return 1 }
        let ns = storage.string as NSString
        var count = 0
        var location = info.paragraph.location
        while location > 0 {
            let previous = ns.paragraphRange(for: NSRange(location: location - 1, length: 0))
            guard let line = listLine(at: previous.location), sharesLevels(line, with: info) else { break }
            if line.lists.count == info.lists.count, line.hasMarker { count += 1 }
            location = previous.location
        }
        // A later paragraph of an item belongs to the item whose marker came before it
        return level.startingItemNumber + count - (info.hasMarker ? 0 : 1)
    }

    func siblings(after info: ListLine) -> [ListLine] {
        guard let storage = textStorage else { return [] }
        var found: [ListLine] = []
        var location = NSMaxRange(info.paragraph)
        while location < storage.length, let next = listLine(at: location), NSMaxRange(next.paragraph) > location,
              sharesLevels(next, with: info) {
            if next.lists.count == info.lists.count, next.hasMarker { found.append(next) }
            location = NSMaxRange(next.paragraph)
        }
        return found
    }

    func sharesLevels(_ line: ListLine, with info: ListLine) -> Bool {
        line.lists.count >= info.lists.count && zip(line.lists, info.lists).allSatisfy { $0 === $1 }
    }

    func renumber(_ line: ListLine, list: NSTextList, number: Int, in text: NSMutableAttributedString, base: Int) {
        guard line.hasMarker else { return }
        let range = NSRange(location: line.innermostMarker.location - base, length: line.innermostMarker.length)
        guard range.location >= 0, NSMaxRange(range) <= text.length else { return }
        let attrs = text.attributes(at: range.location, effectiveRange: nil)
        text.replaceCharacters(in: range, with: NSAttributedString(string: AttributedBridge.marker(list, number: number),
                                                                    attributes: attrs))
    }

    func applyPlainListEdit(_ edit: AutoList.PlainEdit, info: ListLine) -> Bool {
        guard let storage = textStorage else { return false }
        let ns = storage.string as NSString
        let attrs = bridge.typingAttributes
        switch edit {
        case .newItem(let prefix):
            let caret = selectedRange().location
            let insertion = NSAttributedString(string: "\n" + prefix, attributes: attrs)
            return applyListEdit(NSRange(location: caret, length: 0), insertion, caret: caret + insertion.length)
        case .removeMarker(let length):
            return applyListEdit(NSRange(location: info.line.location, length: length), NSAttributedString(),
                                 caret: info.line.location)
        case .indent, .outdent:
            let current = ns.substring(with: info.line)
            let lines = Array(ns.substring(to: info.line.location).components(separatedBy: "\n").dropLast()) + [current]
            guard let old = AutoList.plainItem(current),
                  let text = AutoList.reindented(lines, at: lines.count - 1, outdent: edit == .outdent),
                  let new = AutoList.plainItem(text) else { return true }
            let prefix = (text as NSString).substring(to: new.prefixLength)
            let caret = selectedRange().location + new.prefixLength - old.prefixLength
            return applyListEdit(NSRange(location: info.line.location, length: old.prefixLength),
                                 NSAttributedString(string: prefix, attributes: attrs),
                                 caret: max(info.line.location + new.prefixLength, caret))
        }
    }

    @discardableResult
    func applyListEdit(_ range: NSRange, _ replacement: NSAttributedString, caret: Int) -> Bool {
        applyListEdit(range, replacement, selection: NSRange(location: caret, length: 0))
    }

    // One undoable replacement with the real text, so Undo restores exactly what was there
    @discardableResult
    func applyListEdit(_ range: NSRange, _ replacement: NSAttributedString, selection: NSRange) -> Bool {
        guard let storage = textStorage, range.location >= 0, NSMaxRange(range) <= storage.length else { return false }
        breakUndoCoalescing()
        undoManager?.beginUndoGrouping()
        defer {
            undoManager?.endUndoGrouping()
            breakUndoCoalescing()
        }
        guard shouldChangeText(in: range, replacementString: replacement.string) else { return false }
        storage.beginEditing()
        storage.replaceCharacters(in: range, with: replacement)
        AttributedBridge.uncapLineHeights(in: storage, range: NSRange(location: range.location, length: replacement.length))
        storage.endEditing()
        let start = min(max(selection.location, 0), storage.length)
        setSelectedRange(NSRange(location: start, length: min(max(selection.length, 0), storage.length - start)))
        didChangeText()
        return true
    }
}

extension ComposerTextView: @MainActor NSTextContentStorageDelegate {
    // TextKit 2 would draw its own marker for a list paragraph; showing the typed one keeps the list's tab stops
    public func textContentStorage(_ textContentStorage: NSTextContentStorage,
                                   textParagraphWith range: NSRange) -> NSTextParagraph? {
        guard range.length > 0, let source = textContentStorage.attributedString, NSMaxRange(range) <= source.length,
              let style = source.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle,
              let list = style.textLists.last else { return nil }
        let shown = NSMutableAttributedString(attributedString: source.attributedSubstring(from: range))
        let whole = NSRange(location: 0, length: shown.length)
        shown.enumerateAttribute(.paragraphStyle, in: whole) { value, part, _ in
            guard let own = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle else { return }
            own.textLists = []
            shown.addAttribute(.paragraphStyle, value: own, range: part)
        }
        let content = AttributedBridge.droppingMarker(whole, in: shown.string as NSString)
        if !AttributedBridge.isOrdered(list), content.location > 2,
           let font = shown.attribute(.font, at: 1, effectiveRange: nil) as? NSFont {
            shown.addAttribute(.font, value: AttributedBridge.bulletFont(size: font.pointSize),
                               range: NSRange(location: 1, length: content.location - 2))
        }
        return NSTextParagraph(attributedString: shown)
    }
}
