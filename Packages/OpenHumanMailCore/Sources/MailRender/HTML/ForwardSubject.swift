import Foundation

// Whether a subject marks a forward: its first prefix, after any [list] tags, is a forward prefix in some language.
// "Re: Fwd: x" is a reply. "VS:" is left out because Finnish clients use it for replies.
public enum ForwardSubject {
    static let prefixes: Set<String> = [
        "fwd", "fw", "wg", "tr", "rv", "enc", "doorst", "pd", "i", "vb", "vl", "ilt", "i\u{307}lt",
        "转发", "轉寄", "轉發", "전달",
    ]

    public static func isForward(_ subject: String) -> Bool {
        var rest = Substring(subject)
        for _ in 0..<4 {
            rest = rest.drop { $0.isWhitespace }
            guard rest.first == "[", let close = rest.firstIndex(of: "]") else { break }
            rest = rest[rest.index(after: close)...]
        }
        rest = rest.drop { $0.isWhitespace }
        guard let colon = rest.prefix(12).firstIndex(where: { $0 == ":" || $0 == "\u{FF1A}" }) else { return false }
        var word = rest[..<colon].trimmingCharacters(in: .whitespaces)
        // Some clients count repeats, as in "Fwd[2]:" or "FW(3):"
        if let open = word.firstIndex(where: { $0 == "[" || $0 == "(" }),
           word[word.index(after: open)...].dropLast().allSatisfy(\.isNumber),
           word.last == "]" || word.last == ")" {
            word = String(word[..<open])
        }
        return prefixes.contains(word.lowercased())
    }
}
