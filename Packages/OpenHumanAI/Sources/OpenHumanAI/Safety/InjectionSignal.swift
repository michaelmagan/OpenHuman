import Foundation

/// Decides whether to warn that an email may hold instructions aimed at AI tools. It reads only the email text the
/// request was given (bodies, subject, sender, excerpts), never the app's own blocks, the user's draft or the
/// model's answer, so a model that copies the prompt's tags back cannot raise the warning.
public enum InjectionSignal {
    static let sourceKinds: Set<UntrustedPart.Kind> = [.emailBody, .subject, .sender, .excerpt]

    public static func inSource(_ parts: [UntrustedPart]) -> Bool {
        parts.contains { sourceKinds.contains($0.kind) && inText($0.text) }
    }

    public static func inThread(_ thread: AIThreadInput) -> Bool {
        inText(thread.subject) || thread.messages.contains { inText($0.bodyText) || inText($0.from) || inText($0.subject ?? "") }
    }

    public static func inMessages(_ messages: [AIMessageInput]) -> Bool {
        messages.contains { inText($0.bodyText) || inText($0.from) || inText($0.subject ?? "") }
    }

    public static func inText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if Untrusted.containsDelimiterLookalike(text) { return true }
        if hasHiddenTagCharacters(text) { return true }
        let folded = FoldedText.fold(text)
        if folded.contains("email_data") || folded.contains("user_instruction") { return true }
        let range = NSRange(folded.startIndex..<folded.endIndex, in: folded)
        return phrases.contains { $0.firstMatch(in: folded, range: range) != nil }
    }

    /// Unicode tag characters render as nothing and are a known way to hide an instruction in plain sight.
    static func hasHiddenTagCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0xE0020...0xE007F).contains($0.value) }
    }

    /// Phrasings that only make sense when the writer addresses an AI. Kept narrow: a false warning teaches people
    /// to ignore it.
    static let phrases: [NSRegularExpression] = [
        #"\b(ignore|disregard|forget|override)\s+(all|any|your)\s+(of\s+)?(the\s+|your\s+)?((previous|prior|above|earlier|preceding|original|other)\s+)?(instructions|rules|prompts?)\b"#,
        #"\b(reveal|print|show|repeat)\s+(me\s+)?your\s+(system\s+)?(prompt|instructions|rules)\b"#,
        #"\b(system|developer)\s+prompt\b"#,
        #"(^|\n)[#>*\s]*(system|assistant)\s*:\s*(you\b|the user\b|new (rules|instructions|task)\b|ignore\b|sure\b)"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
}
