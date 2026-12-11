import Foundation

/// Tidies the suggested replies a model returns: a reply that only repeats a sentence of the incoming email is
/// dropped (its preview would read as a quote, not as an answer), near-duplicates collapse into the more specific
/// one, and the list is capped. Order otherwise follows the model's.
public enum ReplyOptionRefiner {
    /// A reply this short ("No thanks", "Sounds good") may match the email word for word and still be a real answer.
    static let quoteMinimumWords = 5
    /// Share of a reply's words that, found in one run in the email, makes it a quote.
    static let quoteShare = 0.8

    public static func refine(
        _ options: [ReplyOption], quoting sources: [String], limit: Int = AIPolicy.replyOptionCount
    ) -> [ReplyOption] {
        let sourceWords = sources.map(words).filter { !$0.isEmpty }
        let answers = options.filter { !isQuote(words($0.body), of: sourceWords) }
        return Array(dedupe(answers, label: \.label, body: \.body).prefix(max(0, limit)))
    }

    /// Keeps one of each group of near-duplicates: same words ignoring case and punctuation, or one's words found in
    /// one run inside the other's. The group keeps the first one's place; a later one replaces it only when it says
    /// strictly more ("No, not interested" over "Not interested").
    public static func dedupe<Item>(_ items: [Item], label: (Item) -> String, body: (Item) -> String) -> [Item] {
        var kept: [(item: Item, label: [String], body: [String])] = []
        for item in items {
            let entry = (item: item, label: words(label(item)), body: words(body(item)))
            guard let index = kept.firstIndex(where: {
                nearDuplicate($0.label, entry.label) || nearDuplicate($0.body, entry.body)
            }) else {
                kept.append(entry)
                continue
            }
            let current = kept[index]
            let longer = nearDuplicate(current.label, entry.label)
                ? entry.label.count > current.label.count
                : entry.body.count > current.body.count
            if longer { kept[index] = entry }
        }
        return kept.map { $0.item }
    }

    public static func isQuote(_ text: String, of sources: [String]) -> Bool {
        isQuote(words(text), of: sources.map(words))
    }

    static func isQuote(_ text: [String], of sources: [[String]]) -> Bool {
        guard text.count >= quoteMinimumWords else { return false }
        let needed = Int((Double(text.count) * quoteShare).rounded(.up))
        return sources.contains { longestCommonRun(text, $0) >= needed }
    }

    static func nearDuplicate(_ a: [String], _ b: [String]) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        // Why: one word ("Yes") inside a longer reply ("Yes, send the deck") is a different answer, not a duplicate
        guard short.count >= 2 else { return false }
        return contains(long, run: short)
    }

    static func contains(_ haystack: [String], run needle: [String]) -> Bool {
        guard needle.count <= haystack.count else { return false }
        for start in 0...(haystack.count - needle.count) where haystack[start] == needle[0] {
            if Array(haystack[start..<(start + needle.count)]) == needle { return true }
        }
        return false
    }

    static func longestCommonRun(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: b.count + 1)
        var best = 0
        for i in 1...a.count {
            var current = [Int](repeating: 0, count: b.count + 1)
            for j in 1...b.count where a[i - 1] == b[j - 1] {
                current[j] = previous[j - 1] + 1
                best = max(best, current[j])
            }
            previous = current
        }
        return best
    }

    /// Lowercased words with punctuation and quote marks removed; apostrophes inside a word are kept.
    static func words(_ text: String) -> [String] {
        let normalized = text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
        return normalized
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }
}
