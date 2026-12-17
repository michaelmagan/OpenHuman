import Foundation

// Whether a subject marks a forward: its first prefix, after any [list] tags and tag words such as "EXTERNAL:", is a
// forward prefix in some language. "Re: Fwd: x" is a reply.
public enum ForwardSubject {
    static let prefixes: Set<String> = [
        "fwd", "fw", "wg", "tr", "rv", "enc", "doorst", "pd", "i", "vb", "vl", "ilt", "i\u{307}lt",
        // Chinese, Korean, then Hebrew, Greek and Arabic as Outlook writes them
        "转发", "轉寄", "轉發", "전달", "\u{5D4}\u{5E2}\u{5D1}\u{5E8}", "\u{5D4}\u{5D5}\u{5E2}\u{5D1}\u{5E8}", "\u{3C0}\u{3C1}\u{3B8}",
        "\u{625}\u{639}\u{627}\u{62F}\u{629} \u{62A}\u{648}\u{62C}\u{64A}\u{647}",
    ]
    // Why: mail gateways put these in front of the subject; they say nothing about reply or forward
    static let tagWords: Set<String> = [
        "external", "ext", "extern", "caution", "external email", "external sender", "external message",
    ]
    // Why: Finnish clients write "VS:" for a reply, so it counts as a forward only from a Norwegian or Danish sender
    static let nordicForward = "vs"
    static let nordicDomains = [".no", ".dk"]

    public static func isForward(_ subject: String, from sender: String? = nil) -> Bool {
        var rest = Substring(subject)
        for _ in 0..<4 {
            rest = skipTagGroups(rest)
            guard let colon = rest.prefix(16).firstIndex(where: { $0 == ":" || $0 == "\u{FF1A}" }) else { return false }
            let word = Self.word(rest[..<colon])
            if prefixes.contains(word) { return true }
            if word == nordicForward { return isNordic(sender) }
            guard tagWords.contains(word) else { return false }
            rest = rest[rest.index(after: colon)...]
        }
        return false
    }

    // Drops leading tags such as "[list]", "(EXT)" or "*EXTERNAL*"
    static func skipTagGroups(_ subject: Substring) -> Substring {
        var rest = subject
        for _ in 0..<4 {
            rest = rest.drop(while: isBlank)
            guard let open = rest.first, let close = closers[open] else { break }
            // Why: "**URGENT**" doubles its stars, so a run of them opens or closes the group
            let inner = open == "*" ? rest.drop { $0 == "*" } : rest.dropFirst()
            guard let end = inner.prefix(80).firstIndex(of: close) else { break }
            rest = rest[rest.index(after: end)...]
            if open == "*" { rest = rest.drop { $0 == "*" } }
        }
        return rest.drop(while: isBlank)
    }

    static let closers: [Character: Character] = ["[": "]", "(": ")", "*": "*"]

    static func word(_ raw: Substring) -> String {
        var word = String(raw.filter { !isBidiMark($0) }).trimmingCharacters(in: .whitespaces)
        // Some clients count repeats, as in "Fwd[2]:" or "FW(3):"
        if let open = word.firstIndex(where: { $0 == "[" || $0 == "(" }),
           word[word.index(after: open)...].dropLast().allSatisfy(\.isNumber),
           word.last == "]" || word.last == ")" {
            word = String(word[..<open])
        }
        return word.lowercased()
    }

    static func isNordic(_ sender: String?) -> Bool {
        guard let sender, let at = sender.lastIndex(of: "@") else { return false }
        let domain = sender[sender.index(after: at)...].lowercased()
        return nordicDomains.contains { domain.hasSuffix($0) }
    }

    static func isBlank(_ c: Character) -> Bool { c.isWhitespace || isBidiMark(c) }

    // Right-to-left clients may write direction marks around the prefix
    static func isBidiMark(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069: true
            default: false
            }
        }
    }
}
