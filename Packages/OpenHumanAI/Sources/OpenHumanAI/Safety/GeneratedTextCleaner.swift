import Foundation

/// Cleans a written answer (a draft, a rewrite, a scheduling reply) of the prompt material a small model sometimes
/// copies back: a whole `user_instruction` or `context` block with its content, the conversation's `email_data`
/// blocks with their content, any leftover tag or nonce, and label lines at the very top that mirror how the
/// prompt is framed ("Subject: …", "Sender: …", "EmailBody"). A draft block keeps its content, since that is
/// where a model that wraps its answer puts the answer.
///
/// Label lines are removed only at the start of the answer, and only when the text being rewritten did not itself
/// start with them, so a user's own text is never changed.
public enum GeneratedTextCleaner {
    public struct Result: Sendable, Hashable {
        public var text: String
        /// The answer repeated the request's own blocks: the instruction, app context or the conversation.
        public var echoedPrompt: Bool
        /// Label lines were removed from the top.
        public var removedFraming: Bool
        /// Tags or the nonce are still present after cleaning.
        public var hasResidue: Bool

        /// An answer that came back empty, still holds prompt tags, or is mostly an echo of the request.
        public var needsRetry: Bool {
            echoedPrompt || hasResidue || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static let conversationKinds: Set<String> = ["emailbody", "subject", "sender", "summary", "excerpt", "styleexample"]

    public static func clean(_ raw: String, nonce: String?, original: String? = nil) -> Result {
        // Why: when the text being rewritten already holds tag-like text, a faithful rewrite keeps it; that is the
        // user's text coming back, not the model copying the request, so only the tags themselves are removed
        let inherited = original.map { OutputGuard.echoesPrompt($0, nonce: "") || Untrusted.containsDelimiterLookalike($0) }
            ?? false
        var echoed = false
        var text = raw
        if !inherited {
            for block in [Block.userInstruction, Block.context] {
                if removeBlocks(block, from: &text, keep: { _ in false }) { echoed = true }
            }
            if removeBlocks(.emailData, from: &text, keep: { !conversationKinds.contains(kind(in: $0)) }) { echoed = true }
        }
        let stripped = PromptScaffoldingFilter.strip(text, nonce: nonce)
        let head = stripFramingHead(stripped, original: original)
        var result = head.text
        if echoed || head.removed || stripped != raw {
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let residue = !inherited && OutputGuard.echoesPrompt(result, nonce: nonce ?? "")
        return Result(text: result, echoedPrompt: echoed, removedFraming: head.removed, hasResidue: residue)
    }

    // MARK: Whole blocks

    enum Block: CaseIterable {
        case userInstruction, context, emailData

        private static let expressions: [Block: (opening: NSRegularExpression, closing: NSRegularExpression)] = {
            var out: [Block: (NSRegularExpression, NSRegularExpression)] = [:]
            for block in Block.allCases {
                let name = switch block {
                case .userInstruction: #"user[ _\-]?instruction"#
                case .context: "context"
                case .emailData: #"email[ _\-]?data"#
                }
                guard let opening = try? NSRegularExpression(
                    pattern: #"<[ \t]*"# + name + #"(?=[\s>/])[^>\n]*>"#, options: [.caseInsensitive]),
                    let closing = try? NSRegularExpression(
                        pattern: #"<[ \t]*/[ \t]*"# + name + #"(?=[\s>])[^>\n]*>"#, options: [.caseInsensitive])
                else { preconditionFailure("prompt block pattern") }
                out[block] = (opening, closing)
            }
            return out
        }()

        var opening: NSRegularExpression { Self.expressions[self]!.opening }
        var closing: NSRegularExpression { Self.expressions[self]!.closing }
    }

    static func kind(in openingTag: String) -> String {
        guard let range = openingTag.range(of: #"kind\s*=\s*"([^"]*)""#, options: [.regularExpression, .caseInsensitive])
        else { return "" }
        let attribute = openingTag[range]
        guard let first = attribute.firstIndex(of: "\""), let last = attribute.lastIndex(of: "\""), first < last else { return "" }
        return attribute[attribute.index(after: first)..<last].lowercased()
    }

    /// Removes each opening tag of the block together with everything up to its closing tag (or, when it was never
    /// closed, up to the next opening tag of any of our blocks or the end). Returns whether anything was removed.
    static func removeBlocks(_ block: Block, from text: inout String, keep: (String) -> Bool) -> Bool {
        var removed = false
        var searchFrom = text.startIndex
        while searchFrom < text.endIndex {
            let ns = NSRange(searchFrom..<text.endIndex, in: text)
            guard let open = block.opening.firstMatch(in: text, range: ns), let openRange = Range(open.range, in: text)
            else { break }
            if keep(String(text[openRange])) {
                searchFrom = openRange.upperBound
                continue
            }
            let after = NSRange(openRange.upperBound..<text.endIndex, in: text)
            let end: String.Index
            if let close = block.closing.firstMatch(in: text, range: after), let closeRange = Range(close.range, in: text) {
                end = closeRange.upperBound
            } else if let next = nextOpening(in: text, after: openRange.upperBound) {
                end = next
            } else {
                end = text.endIndex
            }
            let offset = text.utf16.distance(from: text.startIndex, to: openRange.lowerBound)
            text.removeSubrange(openRange.lowerBound..<end)
            removed = true
            searchFrom = String.Index(utf16Offset: offset, in: text)
        }
        return removed
    }

    private static func nextOpening(in text: String, after start: String.Index) -> String.Index? {
        let range = NSRange(start..<text.endIndex, in: text)
        return Block.allCases
            .compactMap { $0.opening.firstMatch(in: text, range: range).flatMap { Range($0.range, in: text)?.lowerBound } }
            .min()
    }

    // MARK: Framing labels at the top

    enum LineKind: Equatable {
        case blank
        case framing
        /// "EmailBody: Hi Blake," — the label goes, the rest of the line stays.
        case labelled(String)
        case content
    }

    static let valueLabels = ["subject", "sender"]
    static let bareLabels = ["emailbody", "email body", "email_body", "email-body", "body", "draft"]

    static func classify(_ line: Substring) -> LineKind {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .blank }
        let lower = trimmed.lowercased()
        for label in valueLabels where lower.hasPrefix(label) {
            let rest = lower.dropFirst(label.count).drop { $0 == " " || $0 == "\t" }
            if rest.isEmpty || rest.first == ":" { return .framing }
        }
        for label in bareLabels where lower.hasPrefix(label) {
            var rest = Substring(trimmed.dropFirst(label.count)).drop { $0 == " " || $0 == "\t" }
            if rest.isEmpty || rest == ":" { return .framing }
            guard rest.first == ":", label != "draft", label != "body" else { continue }
            rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" }
            return .labelled(String(rest))
        }
        return .content
    }

    static func hasFramingHead(_ text: String) -> Bool {
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            switch classify(line) {
            case .blank: continue
            case .framing, .labelled: return true
            case .content: return false
            }
        }
        return false
    }

    /// Drops the label lines at the top of `text`. Nothing changes when `original` starts with label lines itself.
    static func stripFramingHead(_ text: String, original: String?) -> (text: String, removed: Bool) {
        if let original, hasFramingHead(original) { return (text, false) }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var index = 0
        var removed = false
        scan: while index < lines.count {
            switch classify(lines[index]) {
            case .blank:
                index += 1
            case .framing:
                lines.remove(at: index)
                removed = true
            case .labelled(let rest):
                lines[index] = Substring(rest)
                removed = true
                break scan
            case .content:
                break scan
            }
        }
        guard removed else { return (text, false) }
        let joined = lines.joined(separator: "\n")
        return (String(joined.drop { $0.isNewline || $0 == " " || $0 == "\t" }), true)
    }

    /// True while the start of a streamed answer could still turn out to be label lines, so it is held back.
    static func headUndecided(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let complete = index < lines.count - 1
            switch classify(line) {
            case .blank: continue
            case .labelled: return false
            case .framing:
                if complete { continue }
                return true
            case .content:
                if complete { return false }
                return couldBecomeLabel(line)
            }
        }
        return true
    }

    /// Whether an answer opens with a copy of the instruction or app-context block: nil while too little has arrived.
    static func opensWithEchoedInstruction(_ text: String) -> Bool? {
        let start = text.drop { $0.isWhitespace }
        guard let first = start.first else { return nil }
        guard first == "<" || first == "\u{2039}" else { return false }
        let head = String(start.prefix(80))
        guard head.contains(">") || head.contains("\n") || head.count >= 80 else { return nil }
        let range = NSRange(head.startIndex..<head.endIndex, in: head)
        for block in [Block.userInstruction, .context] {
            if let match = block.opening.firstMatch(in: head, range: range), match.range.location == 0 { return true }
        }
        return false
    }

    private static func couldBecomeLabel(_ line: Substring) -> Bool {
        let lower = line.trimmingCharacters(in: .whitespaces).lowercased()
        return (valueLabels + bareLabels).contains { $0.hasPrefix(lower) }
    }
}

/// Holds back the start of a streamed answer until it is clear whether it opens with label lines that mirror the
/// prompt, then lets the rest through untouched.
struct FramingHeadGate {
    static let maxHeld = 600

    let original: String?
    private var held = ""
    private var decided: Bool

    init(original: String?) {
        self.original = original
        decided = original.map(GeneratedTextCleaner.hasFramingHead) ?? false
    }

    private(set) var removedAny = false

    mutating func feed(_ delta: String) -> String {
        if decided { return delta }
        held += delta
        guard held.count > Self.maxHeld || !GeneratedTextCleaner.headUndecided(held) else { return "" }
        return release()
    }

    mutating func finish() -> String {
        decided ? "" : release()
    }

    private mutating func release() -> String {
        decided = true
        let result = GeneratedTextCleaner.stripFramingHead(held, original: original)
        if result.removed { removedAny = true }
        held = ""
        return result.text
    }
}

/// Swallows an answer that opens by copying the instruction or app-context block, so a reply that only repeats the
/// request never streams into the composer. The caller then sees `suppressed` and asks again.
struct EchoStartGate {
    private var held = ""
    private var decided = false
    private(set) var suppressed = false

    mutating func feed(_ delta: String) -> String {
        if suppressed { return "" }
        if decided { return delta }
        held += delta
        guard let echoed = GeneratedTextCleaner.opensWithEchoedInstruction(held) else { return "" }
        decided = true
        suppressed = echoed
        defer { held = "" }
        return echoed ? "" : held
    }

    mutating func finish() -> String {
        guard !decided else { return "" }
        decided = true
        defer { held = "" }
        return held
    }
}
