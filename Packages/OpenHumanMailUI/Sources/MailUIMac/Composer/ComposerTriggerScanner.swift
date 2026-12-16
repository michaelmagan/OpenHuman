import Foundation
import MailFeatures

/// Scans only the local UTF-16 token immediately before the caret on `NSTextStorage.mutableString`, avoiding
/// full-document `String` bridging and `[UInt16]` array copies on every keystroke.
enum ComposerTriggerScanner {
    private static let atSign: UInt16 = 0x40
    private static let plusSign: UInt16 = 0x2B
    private static let semicolon: UInt16 = 0x3B
    private static let space: UInt16 = 0x20
    private static let tab: UInt16 = 0x09

    static func mentionPending(in text: NSString, caret: Int) -> (range: Range<Int>, query: String)? {
        let length = text.length
        guard caret > 0, caret <= length else { return nil }
        let limit = max(0, caret - MentionTrigger.maxQueryLength)
        var i = caret
        while i > limit, isMentionQueryUnit(text.character(at: i - 1)) { i -= 1 }
        if i > 0, isMentionQueryUnit(text.character(at: i - 1)) { return nil }
        guard i > 0, isMentionTrigger(text.character(at: i - 1)), isMentionWordStart(text, i - 1) else { return nil }
        return ((i - 1)..<caret, decodeUTF16(text, range: i..<caret))
    }

    @MainActor
    static func mentionPending(in textView: ComposerTextView, caret: Int) -> (range: Range<Int>, query: String)? {
        guard let storage = textView.textStorage else { return nil }
        return mentionPending(in: storage.mutableString, caret: caret)
    }

    static func snippetDetect(in text: NSString, caret: Int, shortcuts: Set<String>) -> SnippetTrigger? {
        let length = text.length
        guard caret >= 2, caret <= length else { return nil }
        let typed = text.character(at: caret - 1)
        if typed == semicolon {
            guard text.character(at: caret - 2) == semicolon, isSnippetWordStart(text, caret - 2) else { return nil }
            return .openPicker(range: (caret - 2)..<caret, query: "")
        }
        if typed == space || typed == tab {
            guard !shortcuts.isEmpty, let start = snippetTriggerStart(text, before: caret - 1) else { return nil }
            let name = decodeUTF16(text, range: (start + 2)..<(caret - 1)).lowercased()
            guard !name.isEmpty, shortcuts.contains(name) else { return nil }
            return .expand(range: start..<caret, shortcut: name)
        }
        return nil
    }

    @MainActor
    static func snippetDetect(in textView: ComposerTextView, caret: Int, shortcuts: Set<String>) -> SnippetTrigger? {
        guard let storage = textView.textStorage else { return nil }
        return snippetDetect(in: storage.mutableString, caret: caret, shortcuts: shortcuts)
    }

    static func snippetPendingQuery(in text: NSString, caret: Int) -> (range: Range<Int>, query: String)? {
        let length = text.length
        guard caret >= 2, caret <= length, let start = snippetTriggerStart(text, before: caret) else { return nil }
        return (start..<caret, decodeUTF16(text, range: (start + 2)..<caret))
    }

    @MainActor
    static func snippetPendingQuery(in textView: ComposerTextView, caret: Int) -> (range: Range<Int>, query: String)? {
        guard let storage = textView.textStorage else { return nil }
        return snippetPendingQuery(in: storage.mutableString, caret: caret)
    }

    private static func snippetTriggerStart(_ text: NSString, before end: Int) -> Int? {
        var i = end
        while i > 0, isSnippetNameChar(text.character(at: i - 1)) { i -= 1 }
        guard i >= 2, text.character(at: i - 1) == semicolon, text.character(at: i - 2) == semicolon,
              isSnippetWordStart(text, i - 2) else {
            return nil
        }
        return i - 2
    }

    private static func isMentionTrigger(_ c: UInt16) -> Bool {
        c == atSign || c == plusSign
    }

    private static func isMentionWordStart(_ text: NSString, _ index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = text.character(at: index - 1)
        return previous == 0x20 || previous == 0x09 || previous == 0x0A || previous == 0x0D || previous == 0xA0
            || previous == 0x2028 || previous == 0x2029 || previous == 0x28 || previous == 0x5B
    }

    private static func isMentionQueryUnit(_ c: UInt16) -> Bool {
        if c >= 0x80 { return c != 0xA0 && c != 0x2028 && c != 0x2029 && c != 0x200B }
        return (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39)
            || c == 0x2E || c == 0x5F || c == 0x2D || c == 0x27
    }

    private static func isSnippetWordStart(_ text: NSString, _ index: Int) -> Bool {
        guard index > 0 else { return true }
        let previous = text.character(at: index - 1)
        return previous == 0x20 || previous == 0x09 || previous == 0x0A || previous == 0x0D || previous == 0xA0
            || previous == 0x2028 || previous == 0x2029 || previous == 0x28
    }

    private static func isSnippetNameChar(_ c: UInt16) -> Bool {
        (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39) || c == 0x5F || c == 0x2D
    }

    private static func decodeUTF16(_ text: NSString, range: Range<Int>) -> String {
        let count = range.count
        guard count > 0 else { return "" }
        var units = [UInt16](repeating: 0, count: count)
        text.getCharacters(&units, range: NSRange(location: range.lowerBound, length: count))
        return String(decoding: units, as: UTF16.self)
    }
}
