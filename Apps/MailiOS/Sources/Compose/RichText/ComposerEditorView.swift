import MailActions
import MailFeatures
import MailModel
import MailRender
import MailTheme
import SwiftUI
import UIKit

/// The rich body editor inside the compose sheet. It grows with its content, so the recipients, the body and the
/// footer scroll together.
struct ComposerEditorView: UIViewRepresentable {
    let session: ComposeSession
    let manager: ComposeManager
    let theme: ThemeTokens
    let touch: TouchTheme
    let formatBar: FormatBarModel
    let placeholder: String
    var focusOnAppear = false
    var minHeight: CGFloat = 0
    var onLink: (URL?) -> Void = { _ in }
    var onTyped: ((String, Int) -> Void)?
    var onEdited: ((String, Int) -> Void)?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let revision: Int
    private let pendingSnippet: UUID?
    private let isPlainText: Bool
    private let autoLists: Bool
    private let pastedImageSize: InlineImageSize

    init(session: ComposeSession, manager: ComposeManager, theme: ThemeTokens, touch: TouchTheme,
         formatBar: FormatBarModel, placeholder: String, focusOnAppear: Bool = false, minHeight: CGFloat = 0,
         onLink: @escaping (URL?) -> Void = { _ in },
         onTyped: ((String, Int) -> Void)? = nil,
         onEdited: ((String, Int) -> Void)? = nil) {
        self.session = session
        self.manager = manager
        self.theme = theme
        self.touch = touch
        self.formatBar = formatBar
        self.placeholder = placeholder
        self.focusOnAppear = focusOnAppear
        self.minHeight = minHeight
        self.onLink = onLink
        self.onTyped = onTyped
        self.onEdited = onEdited
        revision = session.documentRevision
        pendingSnippet = session.pendingSnippet?.id
        isPlainText = session.isPlainText
        autoLists = manager.textSettings.flags(for: session.account).autoLists
        pastedImageSize = manager.textSettings.pastedImageSize
    }

    func makeCoordinator() -> Coordinator { Coordinator(session: session, manager: manager) }

    func makeUIView(context: Context) -> ComposerTextView {
        let text = ComposerTextView(bridge: AttributedBridge(theme: theme))
        text.delegate = context.coordinator
        text.placeholder = placeholder
        context.coordinator.attach(text, formatBar: formatBar, touch: touch)
        context.coordinator.onLink = onLink
        context.coordinator.onTyped = onTyped
        context.coordinator.onEdited = onEdited
        configure(text)
        context.coordinator.sync(text)
        if focusOnAppear {
            DispatchQueue.main.async { [weak text] in _ = text?.becomeFirstResponder() }
        }
        return text
    }

    func updateUIView(_ text: ComposerTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onLink = onLink
        coordinator.onTyped = onTyped
        coordinator.onEdited = onEdited
        if formatBar.theme.resolved != touch.resolved { formatBar.theme = touch }
        _ = dynamicTypeSize // a change of text size rebuilds the fonts below
        let bridge = AttributedBridge(theme: theme)
        if text.bridge.font != bridge.font || text.bridge.textColor != bridge.textColor
            || text.bridge.linkColor != bridge.linkColor || text.bridge.placeholderColor != bridge.placeholderColor {
            text.bridge = bridge
            coordinator.reload(text)
        }
        text.placeholder = placeholder
        configure(text)
        coordinator.sync(text)
    }

    private func configure(_ text: ComposerTextView) {
        text.autoListsOn = autoLists
        text.isPlainTextMode = isPlainText
        text.pastedImageSize = pastedImageSize
        if formatBar.isPlainText != isPlainText { formatBar.isPlainText = isPlainText }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView text: ComposerTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: max(text.contentHeight(forWidth: width), minHeight))
    }

    static func dismantleUIView(_ text: ComposerTextView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        let session: ComposeSession
        let manager: ComposeManager
        weak var textView: ComposerTextView?
        var onLink: (URL?) -> Void = { _ in }
        var onTyped: ((String, Int) -> Void)?
        var onEdited: ((String, Int) -> Void)?
        /// Called each time the whole body is converted for the session; lets a test count conversions.
        var onDocumentRead: (() -> Void)?
        private var appliedRevision = -1
        private var appliedSnippet: UUID?
        private var images: [String: InlineImageContent] = [:]
        private var accessory: FormatAccessoryView?

        init(session: ComposeSession, manager: ComposeManager) {
            self.session = session
            self.manager = manager
        }

        func attach(_ text: ComposerTextView, formatBar: FormatBarModel, touch: TouchTheme) {
            textView = text
            session.editor = self
            session.formatter = self
            let session = self.session
            formatBar.theme = touch
            formatBar.command = { [weak self] command in
                if command == .link { self?.requestLink() } else { self?.applyFormat(command) }
            }
            formatBar.changeLevel = { [weak self] outdent in
                self?.textView?.changeListLevel(outdent: outdent)
                self?.publishFormat()
            }
            formatBar.dismissKeyboard = { [weak text] in _ = text?.resignFirstResponder() }
            let bar = FormatAccessoryView(model: formatBar)
            accessory = bar
            text.inputAccessoryView = bar
            text.onFiles = { urls in session.attach(urls) }
            text.onTyped = { [weak self] string, caret in self?.onTyped?(string, caret) }
            text.onInlineImageData = { data, fileExtension in session.addInlineImage(data: data, fileExtension: fileExtension) }
            text.inlineImageKnown = { contentID in session.hasInlineImage(contentID) }
            text.inlineImageProvider = { [weak self] ref in self?.image(ref) }
            text.onPasteCleaned = { report in session.didPaste(report) }
            text.onReload = { session.dropMentionUndo() }
            self.formatBar = formatBar
        }

        private var formatBar: FormatBarModel?

        func detach() {
            if session.editor === self { session.editor = nil }
            if session.formatter === self { session.formatter = nil }
            textView?.inputAccessoryView = nil
        }

        private func image(_ ref: InlineImageRef) -> InlineImageContent? {
            if let known = images[ref.contentID] { return known }
            guard let content = InlineImageContent.load(session.inlineImageFile(ref.contentID)) else { return nil }
            images[ref.contentID] = content
            return content
        }

        func sync(_ text: ComposerTextView) {
            if session.documentRevision != appliedRevision {
                let first = appliedRevision < 0
                appliedRevision = session.documentRevision
                if first || text.document != session.document {
                    text.load(session.document, keepingUndo: !first)
                    session.editorReloaded(self)
                }
            }
            if let insertion = session.pendingSnippet, insertion.id != appliedSnippet {
                appliedSnippet = insertion.id
                let unresolved = text.insert(insertion)
                session.updateBody(text.document)
                session.didInsertSnippet(insertion, unresolved: unresolved)
                _ = text.becomeFirstResponder()
            }
        }

        func reload(_ text: ComposerTextView) {
            text.load(session.document, keepingUndo: true)
            session.editorReloaded(self)
        }

        // MARK: Delegate

        func textViewDidChange(_ text: UITextView) {
            guard let text = text as? ComposerTextView else { return }
            guard text.markedTextRange == nil else { return }
            text.normalizeAttributes()
            // The session reads the body from this editor when something needs it, or after typing pauses
            session.bodyEdited(in: self)
            publishFormat()
            text.invalidateIntrinsicContentSize()
            onEdited?(text.text, text.selectedRange.location)
            DispatchQueue.main.async { [weak text] in text?.revealCaretInEnclosingScrollViews() }
        }

        func textViewDidChangeSelection(_ text: UITextView) {
            guard let text = text as? ComposerTextView else { return }
            text.keepTheLastEmptyLineOutOfLists()
            publishFormat()
            if text.markedTextRange == nil { onEdited?(text.text, text.selectedRange.location) }
        }

        func publishFormat() {
            guard let textView else { return }
            let state = textView.formatState
            session.updateFormatState(state)
            if formatBar?.state != state { formatBar?.state = state }
        }

        /// Puts a picture the session already holds at the cursor.
        func insertImage(_ ref: InlineImageRef) {
            textView?.insertPasted(RichTextDocument(blocks: [.image(ref)]))
            publishFormat()
        }

        // MARK: Links

        func requestLink() {
            guard let textView else { return }
            onLink(textView.currentLink)
        }

        func applyLink(_ url: URL?) {
            textView?.setLink(url)
            publishFormat()
        }

        /// The address the link dialog starts with: the link under the cursor, the selection if it is one, or the pasteboard.
        func suggestedLink(current: URL?) -> String {
            if let current { return current.absoluteString }
            if let textView, textView.selectedRange.length > 0 {
                let selected = (textView.textStorage.string as NSString).substring(with: textView.selectedRange)
                if let url = ComposePaste.linkURL(fromPastedText: selected) { return url.absoluteString }
            }
            if let raw = UIPasteboard.general.string, let url = ComposePaste.linkURL(fromPastedText: raw) {
                return url.absoluteString
            }
            return ""
        }
    }
}

extension ComposerEditorView.Coordinator: ComposeTextEditing {
    var editorText: String { textView?.textStorage.string ?? "" }

    var editorDocument: RichTextDocument? {
        onDocumentRead?()
        return textView?.document
    }

    /// True when nothing but whitespace is typed. Stops at the first visible character, so it does not grow with the draft.
    var editorIsEmpty: Bool {
        guard let string = textView?.textStorage.string else { return true }
        return !string.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    var editorSelection: Range<Int> {
        guard let range = textView?.selectedRange, range.location != NSNotFound else { return 0..<0 }
        return range.location..<(range.location + range.length)
    }

    func replaceText(in range: Range<Int>, with text: String) -> Bool {
        textView?.replaceText(in: NSRange(location: range.lowerBound, length: range.count), with: text) ?? false
    }

    func replaceText(in range: Range<Int>, with document: RichTextDocument) -> Range<Int>? {
        guard let textView,
              let placed = textView.replaceText(in: NSRange(location: range.lowerBound, length: range.count), with: document)
        else { return nil }
        return placed.location..<NSMaxRange(placed)
    }

    func document(in range: Range<Int>) -> RichTextDocument? {
        guard !session.isPlainText, let textView, range.lowerBound >= 0, range.upperBound <= textView.textStorage.length else {
            return nil
        }
        let part = textView.textStorage.attributedSubstring(from: NSRange(location: range.lowerBound, length: range.count))
        return textView.bridge.document(part)
    }

    func focusEditor() {
        _ = textView?.becomeFirstResponder()
    }

    var isOnScreen: Bool { textView?.window != nil }

    var editorUndoManager: UndoManager? { textView?.undoManager }

    func placeCaret(at offset: Int) {
        guard let textView else { return }
        textView.selectedRange = NSRange(location: min(max(0, offset), textView.textStorage.length), length: 0)
    }
}

extension ComposerEditorView.Coordinator: ComposeFormatEditing {
    func applyFormat(_ command: ComposeFormatCommand) {
        guard let textView else { return }
        if command == .link {
            requestLink()
            return
        }
        if !textView.isFirstResponder { _ = textView.becomeFirstResponder() }
        textView.apply(command)
        publishFormat()
    }
}
