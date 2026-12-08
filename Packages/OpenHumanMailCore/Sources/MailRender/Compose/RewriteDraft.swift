import Foundation

// A draft prepared for an AI rewrite. The model gets only the words. Pictures, quoted text, a typed "-- " signature
// and link targets stay here and are put back around the new words, so a model can't lose, copy or invent them.
public struct RewriteDraft: Sendable, Hashable {
    public typealias Block = RichTextDocument.Block
    public typealias Inline = RichTextDocument.Inline

    // The words the model sees: no image data, no placeholders, no link targets
    public let text: String
    let lines: [String]
    let kept: [Kept]
    let tail: [Block]
    let spans: [Span]
    let leading: Int
    let trailing: Int

    struct Kept: Sendable, Hashable {
        var block: Block
        // How many non-blank lines of `text` come before it
        var after: Int
        var blankBefore = false
        var blankAfter = false
    }

    struct Span: Sendable, Hashable {
        var text: String
        var link: URL?
        var mention: Mention?
        var marks: RichTextDocument.Marks
    }

    // True when replacing the range with plain text would lose something
    public var keepsParts: Bool {
        !kept.isEmpty || !tail.isEmpty || spans.contains { $0.link != nil || $0.mention != nil }
    }

    public var hasWords: Bool { !lines.isEmpty }

    public var imageIDs: [String] { RichTextDocument(blocks: kept.map(\.block) + tail).inlineImageIDs }

    public init(_ document: RichTextDocument) {
        var blocks = document.blocks
        let leading = blocks.prefix { Self.isEmpty($0) }.count
        blocks.removeFirst(leading)
        var tail: [Block] = []
        if let start = blocks.firstIndex(where: Self.isSignatureLine) {
            tail = Array(blocks[start...])
            blocks.removeSubrange(start...)
        }
        let trailing = blocks.reversed().prefix { Self.isEmpty($0) }.count
        blocks.removeLast(trailing)

        var lines: [String] = []
        var kept: [Kept] = []
        var spans: [Span] = []
        var nonBlank: [String] = []
        var lastWasKept = false
        var skipBlank = false
        for block in blocks {
            switch block {
            case .image, .quote:
                let blankBefore = lines.last == ""
                kept.append(Kept(block: block, after: nonBlank.count, blankBefore: blankBefore))
                skipBlank = blankBefore
                lastWasKept = true
            case .paragraph where Self.isEmpty(block):
                if lastWasKept, !kept.isEmpty { kept[kept.count - 1].blankAfter = true }
                lastWasKept = false
                if skipBlank {
                    skipBlank = false
                    continue
                }
                lines.append("")
            case .paragraph, .list:
                lastWasKept = false
                skipBlank = false
                var images: [Block] = []
                let words = Self.wordsOnly(block, images: &images)
                spans += Self.spans(in: words)
                for line in Self.lines(of: Self.flatten(words)) {
                    lines.append(line)
                    if !line.trimmingCharacters(in: .whitespaces).isEmpty { nonBlank.append(Self.normalized(line)) }
                }
                for image in images { kept.append(Kept(block: image, after: nonBlank.count)) }
            }
        }
        while lines.first == "" { lines.removeFirst() }
        while lines.last == "" { lines.removeLast() }
        self.text = lines.joined(separator: "\n")
        self.lines = nonBlank
        self.kept = kept
        self.tail = tail
        self.spans = spans
        self.leading = leading
        self.trailing = trailing
    }

    // The new words with everything kept put back: pictures and quotes next to the line they followed when that line
    // can still be found, below the new words when it can't; links and formatting on words that survived
    public func merged(_ rewritten: String) -> RichTextDocument {
        let cleaned = cleanedLines(rewritten)
        var out: [Block] = cleaned.map { .paragraph($0.isEmpty ? [] : [.text($0, [])]) }
        var rows: [(block: Int, text: String)] = []
        for (index, line) in cleaned.enumerated() where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            rows.append((index, Self.normalized(line)))
        }

        var unplacedLinks: [Inline] = []
        for span in spans {
            var placed = false
            for index in out.indices {
                guard case .paragraph(let inlines) = out[index], let applied = Self.apply(span, to: inlines) else { continue }
                out[index] = .paragraph(applied)
                placed = true
                break
            }
            if !placed, let url = span.link {
                if !unplacedLinks.isEmpty { unplacedLinks.append(.text(" ", [])) }
                unplacedLinks.append(.link(url, [.text(span.text, span.marks)]))
            }
        }
        if !unplacedLinks.isEmpty {
            if let last = out.last, !Self.isEmpty(last) { out.append(.paragraph([])) }
            out.append(.paragraph(unplacedLinks))
        }

        var groups: [Int: [Kept]] = [:]
        var floor = 0
        var floorRow = 0
        for var part in kept {
            let (gap, row) = place(part, rows: rows, fromRow: floorRow, bottom: out.count)
            if gap == out.count, part.after < lines.count { part.blankBefore = true }
            let at = max(gap, floor)
            groups[at, default: []].append(part)
            floor = at
            if let row { floorRow = max(floorRow, row) }
        }

        var body: [Block] = []
        func emitKept(_ part: Kept, next: Block?) {
            if part.blankBefore, let last = body.last, !Self.isEmpty(last) { body.append(.paragraph([])) }
            body.append(part.block)
            if part.blankAfter, let next, !Self.isEmpty(next) { body.append(.paragraph([])) }
        }
        for index in 0...out.count {
            let group = groups[index] ?? []
            for (n, part) in group.enumerated() {
                let next: Block? = n + 1 < group.count ? group[n + 1].block : (index < out.count ? out[index] : nil)
                emitKept(part, next: next)
            }
            if index < out.count {
                if Self.isEmpty(out[index]), let last = body.last, Self.isEmpty(last), !group.isEmpty { continue }
                body.append(out[index])
            }
        }
        while let last = body.last, Self.isEmpty(last) { body.removeLast() }
        while let first = body.first, Self.isEmpty(first) { body.removeFirst() }

        let empty = Array(repeating: Block.paragraph([]), count: 1)
        var blocks: [Block] = []
        for _ in 0..<leading { blocks += empty }
        blocks += body
        for _ in 0..<trailing { blocks += empty }
        blocks += tail
        return RichTextDocument(blocks: blocks)
    }

    // Where a kept part goes: the gap before output block `gap`, and the row it was matched to
    private func place(_ part: Kept, rows: [(block: Int, text: String)], fromRow: Int, bottom: Int) -> (Int, Int?) {
        let total = lines.count
        if part.after >= total { return (bottom, nil) }
        if part.after == 0 { return (0, nil) }
        if rows.count == total { return (rows[part.after - 1].block + 1, part.after - 1) }
        if let row = Self.bestMatch(lines[part.after - 1], in: rows, from: fromRow) {
            return (rows[row].block + 1, row)
        }
        if let row = Self.bestMatch(lines[part.after], in: rows, from: fromRow) {
            return (rows[row].block, row)
        }
        return (bottom, nil)
    }

    static func bestMatch(_ line: String, in rows: [(block: Int, text: String)], from start: Int) -> Int? {
        guard start < rows.count else { return nil }
        var best: (row: Int, score: Double)?
        for row in start..<rows.count {
            let score = similarity(line, rows[row].text)
            if score >= 0.5, score > (best?.score ?? 0) { best = (row, score) }
        }
        return best?.row
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1 }
        let left = Set(words(a)), right = Set(words(b))
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        return Double(left.intersection(right).count) / Double(left.union(right).count)
    }

    static func words(_ line: String) -> [String] {
        line.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    static func normalized(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespaces)
    }

    // The model's text as lines: no object characters, no image labels it made up, no blank lines at the ends
    func cleanedLines(_ rewritten: String) -> [String] {
        let original = Set(text.components(separatedBy: "\n").map(Self.normalized))
        var out = rewritten.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .compactMap { raw -> String? in
                let line = raw.replacingOccurrences(of: "\u{FFFC}", with: "")
                    .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                // A line that held only an object character was a picture the model copied, not a blank line
                if raw.contains("\u{FFFC}"), line.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
                if Self.isImageLabel(line), !original.contains(Self.normalized(line)) { return nil }
                return line
            }
        while out.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { out.removeFirst() }
        while out.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { out.removeLast() }
        return out.map { $0.trimmingCharacters(in: .whitespaces).isEmpty ? "" : $0 }
    }

    static func isImageLabel(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.range(of: #"^\[(image|picture|photo|img)(:[^\]]*)?\]$"#, options: .regularExpression) != nil
    }

    static func isEmpty(_ block: Block) -> Bool {
        if case .paragraph(let inlines) = block {
            return ComposeSerializer.text(inlines).trimmingCharacters(in: .whitespaces).isEmpty
        }
        return false
    }

    static func isSignatureLine(_ block: Block) -> Bool {
        guard case .paragraph(let inlines) = block else { return false }
        return ComposeSerializer.text(inlines).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) == "--"
    }

    static func lines(of block: Block) -> [String] {
        ComposeSerializer.text(block, indent: "")
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
    }

    // The block with links turned into their words and pictures taken out (returned in `images`)
    static func wordsOnly(_ block: Block, images: inout [Block]) -> Block {
        switch block {
        case .paragraph(let inlines):
            return .paragraph(inlines)
        case .list(let ordered, let items, let start):
            let stripped = items.map { item in
                item.compactMap { inner -> Block? in
                    if case .image = inner {
                        images.append(inner)
                        return nil
                    }
                    if case .quote = inner {
                        images.append(inner)
                        return nil
                    }
                    return wordsOnly(inner, images: &images)
                }
            }
            return .list(ordered: ordered, items: stripped, start: start)
        case .quote, .image:
            images.append(block)
            return .paragraph([])
        }
    }

    static func flatten(_ block: Block) -> Block {
        switch block {
        case .paragraph(let inlines):
            return .paragraph(flatten(inlines))
        case .list(let ordered, let items, let start):
            return .list(ordered: ordered, items: items.map { $0.map(flatten) }, start: start)
        case .quote(let inner):
            return .quote(inner.map(flatten))
        case .image:
            return block
        }
    }

    static func flatten(_ inlines: [Inline]) -> [Inline] {
        inlines.flatMap { inline -> [Inline] in
            if case .link(_, let inner) = inline { return flatten(inner) }
            return [inline]
        }
    }

    static func spans(in block: Block) -> [Span] {
        switch block {
        case .paragraph(let inlines):
            return spans(in: inlines)
        case .list(_, let items, _):
            return items.flatMap { $0.flatMap { spans(in: $0) } }
        case .quote, .image:
            return []
        }
    }

    static func spans(in inlines: [Inline]) -> [Span] {
        var out: [Span] = []
        for inline in inlines {
            switch inline {
            case .text(let text, let marks):
                if !marks.isEmpty, text.trimmingCharacters(in: .whitespaces).count >= 2 {
                    out.append(Span(text: text.trimmingCharacters(in: .whitespaces), marks: marks))
                }
            case .link(let url, let inner):
                let label = ComposeSerializer.text(inner).trimmingCharacters(in: .whitespacesAndNewlines)
                let marks = inner.lazy.compactMap { inline -> RichTextDocument.Marks? in
                    if case .text(_, let marks) = inline { return marks }
                    return nil
                }.first ?? []
                if !label.isEmpty { out.append(Span(text: label, link: url, marks: marks)) }
            case .mention(let mention):
                out.append(Span(text: mention.label, mention: mention, marks: []))
            case .lineBreak:
                break
            }
        }
        return out
    }

    // Puts the span on its first unformatted, whole-word occurrence; nil when the words aren't there any more
    static func apply(_ span: Span, to inlines: [Inline]) -> [Inline]? {
        for (index, inline) in inlines.enumerated() {
            guard case .text(let text, let marks) = inline, marks.isEmpty,
                  let found = wholeWordRange(of: span.text, in: text) else { continue }
            var replacement: [Inline] = []
            let before = String(text[..<found.lowerBound])
            let after = String(text[found.upperBound...])
            if !before.isEmpty { replacement.append(.text(before, [])) }
            if let mention = span.mention {
                replacement.append(.mention(mention))
            } else if let url = span.link {
                replacement.append(.link(url, [.text(span.text, span.marks)]))
            } else {
                replacement.append(.text(span.text, span.marks))
            }
            if !after.isEmpty { replacement.append(.text(after, [])) }
            var out = inlines
            out.replaceSubrange(index...index, with: replacement)
            return out
        }
        return nil
    }

    static func wholeWordRange(of needle: String, in text: String) -> Range<String.Index>? {
        var searchStart = text.startIndex
        while let found = text.range(of: needle, range: searchStart..<text.endIndex) {
            let leftOK = found.lowerBound == text.startIndex || !isWordCharacter(needle.first)
                || !isWordCharacter(text[text.index(before: found.lowerBound)])
            let rightOK = found.upperBound == text.endIndex || !isWordCharacter(needle.last)
                || !isWordCharacter(text[found.upperBound])
            if leftOK && rightOK { return found }
            searchStart = text.index(after: found.lowerBound)
        }
        return nil
    }

    static func isWordCharacter(_ c: Character?) -> Bool {
        guard let c else { return false }
        return c.isLetter || c.isNumber
    }
}
