import MailActions
import MailFeatures
import MailModel
import MailRender
import MailTheme
import SwiftUI
import UIKit

/// The rich body editor for a snippet in Settings: the compose editor's text view and keyboard bar, without a
/// message around it.
struct SnippetBodyEditor: View {
    let initial: RichTextDocument
    var minHeight: CGFloat = 160
    let onChange: (RichTextDocument) -> Void
    @State private var formatBar = FormatBarModel()
    @State private var handle = Handle()
    @State private var linkDraft: String?
    @State private var hadLink = false
    @Environment(\.touch) private var theme

    @MainActor
    final class Handle {
        weak var coordinator: SnippetRichTextView.Coordinator?
    }

    var body: some View {
        SnippetRichTextView(initial: initial, theme: theme.tokens, touch: theme, formatBar: formatBar, handle: handle,
                            minHeight: minHeight, onChange: onChange, onLink: { current in
            linkDraft = current?.absoluteString ?? handle.coordinator?.suggestedLink() ?? ""
            hadLink = current != nil
        })
        .accessibilityLabel("Body")
        .accessibilityIdentifier("settings.snippets.body")
        .alert("Link", isPresented: Binding(get: { linkDraft != nil }, set: { if !$0 { linkDraft = nil } })) {
            TextField("https://", text: Binding(get: { linkDraft ?? "" }, set: { linkDraft = $0 }))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Add") { apply(ComposeLink.url(from: linkDraft ?? "")) }
            if hadLink { Button("Remove link", role: .destructive) { apply(nil) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func apply(_ url: URL?) {
        handle.coordinator?.applyLink(url)
        linkDraft = nil
    }
}

struct SnippetRichTextView: UIViewRepresentable {
    let initial: RichTextDocument
    let theme: ThemeTokens
    let touch: TouchTheme
    let formatBar: FormatBarModel
    let handle: SnippetBodyEditor.Handle
    let minHeight: CGFloat
    let onChange: (RichTextDocument) -> Void
    let onLink: (URL?) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ComposerTextView {
        let text = ComposerTextView(bridge: AttributedBridge(theme: theme))
        text.accessibilityIdentifier = "settings.snippets.body"
        text.accessibilityLabel = String(localized: "Body")
        text.placeholder = String(localized: "Write the snippet")
        text.delegate = context.coordinator
        context.coordinator.attach(text, formatBar: formatBar, touch: touch)
        context.coordinator.onChange = onChange
        context.coordinator.onLink = onLink
        handle.coordinator = context.coordinator
        text.load(initial)
        context.coordinator.publishFormat()
        return text
    }

    func updateUIView(_ text: ComposerTextView, context: Context) {
        context.coordinator.onChange = onChange
        context.coordinator.onLink = onLink
        if formatBar.theme.resolved != touch.resolved { formatBar.theme = touch }
        _ = dynamicTypeSize
        let bridge = AttributedBridge(theme: theme)
        if text.bridge.font != bridge.font || text.bridge.textColor != bridge.textColor
            || text.bridge.linkColor != bridge.linkColor || text.bridge.placeholderColor != bridge.placeholderColor {
            text.bridge = bridge
            text.load(text.document, keepingUndo: true)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView text: ComposerTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: max(text.contentHeight(forWidth: width), minHeight))
    }

    static func dismantleUIView(_ text: ComposerTextView, coordinator: Coordinator) {
        text.inputAccessoryView = nil
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        weak var textView: ComposerTextView?
        var onChange: (RichTextDocument) -> Void = { _ in }
        var onLink: (URL?) -> Void = { _ in }
        private var formatBar: FormatBarModel?
        private var accessory: FormatAccessoryView?

        func attach(_ text: ComposerTextView, formatBar: FormatBarModel, touch: TouchTheme) {
            textView = text
            self.formatBar = formatBar
            formatBar.theme = touch
            formatBar.isPlainText = false
            formatBar.offersAttach = false
            formatBar.insertSnippet = nil
            formatBar.insertMention = nil
            formatBar.command = { [weak self] command in
                guard let self, let text = self.textView else { return }
                if command == .link {
                    self.onLink(text.currentLink)
                } else {
                    if !text.isFirstResponder { _ = text.becomeFirstResponder() }
                    text.apply(command)
                    self.publishFormat()
                }
            }
            formatBar.changeLevel = { [weak self] outdent in
                self?.textView?.changeListLevel(outdent: outdent)
                self?.publishFormat()
            }
            formatBar.dismissKeyboard = { [weak text] in _ = text?.resignFirstResponder() }
            let bar = FormatAccessoryView(model: formatBar)
            accessory = bar
            text.inputAccessoryView = bar
        }

        func textViewDidChange(_ text: UITextView) {
            guard let text = text as? ComposerTextView, text.markedTextRange == nil else { return }
            text.normalizeAttributes()
            onChange(text.document)
            publishFormat()
            text.invalidateIntrinsicContentSize()
        }

        func textViewDidChangeSelection(_ text: UITextView) {
            guard let text = text as? ComposerTextView else { return }
            text.keepTheLastEmptyLineOutOfLists()
            publishFormat()
        }

        func publishFormat() {
            guard let textView, let formatBar else { return }
            let state = textView.formatState
            if formatBar.state != state { formatBar.state = state }
        }

        func applyLink(_ url: URL?) {
            textView?.setLink(url)
            publishFormat()
            if let textView { onChange(textView.document) }
        }

        /// The address the link dialog starts with: the selection if it is one, or the pasteboard.
        func suggestedLink() -> String {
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
