import Foundation
import MailRender

@MainActor
public protocol ComposeTextEditing: AnyObject {
    var editorText: String { get }
    var editorSelection: Range<Int> { get }
    func replaceText(in range: Range<Int>, with text: String) -> Bool
    // Puts formatted text, such as a bulleted list, in place of the range as one undoable edit; returns where it went
    func replaceText(in range: Range<Int>, with document: RichTextDocument) -> Range<Int>?
    // The formatted content of the range, pictures included; nil for an editor without formatting
    func document(in range: Range<Int>) -> RichTextDocument?
    func focusEditor()
    func placeCaret(at offset: Int)
    var isOnScreen: Bool { get }
    var editorUndoManager: UndoManager? { get }
    // The whole body, formatting and pictures included; nil for an editor that reports its text with `updateBody`
    var editorDocument: RichTextDocument? { get }
    var editorIsEmpty: Bool { get }
}

extension ComposeTextEditing {
    public func placeCaret(at offset: Int) {}
    public var isOnScreen: Bool { true }
    public var editorUndoManager: UndoManager? { nil }
    public func document(in range: Range<Int>) -> RichTextDocument? { nil }
    public var editorDocument: RichTextDocument? { nil }
    public var editorIsEmpty: Bool { editorText.isEmpty }

    // An editor without formatting gets the text part: lists as "- " lines
    public func replaceText(in range: Range<Int>, with document: RichTextDocument) -> Range<Int>? {
        let text = ComposeSerializer.plainText(document, signature: nil)
        guard replaceText(in: range, with: text) else { return nil }
        return range.lowerBound..<(range.lowerBound + (text as NSString).length)
    }

    func text(in range: Range<Int>) -> String? {
        let text = editorText as NSString
        guard range.lowerBound >= 0, range.upperBound <= text.length else { return nil }
        return text.substring(with: NSRange(location: range.lowerBound, length: range.count))
    }

    var fullRange: Range<Int> { 0..<(editorText as NSString).length }
}
