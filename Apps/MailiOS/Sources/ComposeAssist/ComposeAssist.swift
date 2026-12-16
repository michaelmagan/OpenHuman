import MailFeatures
import MailModel
import MailRender
import UIKit

/// The glue between the body editor and the snippet and mention models: what typing does, and what the keyboard
/// buttons do. The models themselves live in MailFeatures and are shared with the Mac.
@MainActor
enum ComposeAssist {
    /// The editor behind a session, when it is the phone's.
    static func textView(of session: ComposeSession) -> ComposerTextView? {
        (session.editor as? ComposerEditorView.Coordinator)?.textView
    }

    /// Called for each typed character: opens the mention list after `@`, opens the snippet list after `;;`, and
    /// expands `;;shortcut` followed by a space.
    static func typed(_ string: String, caret: Int, session: ComposeSession) {
        session.updateMention(in: string, caret: caret, mayOpen: true)
        switch SnippetTrigger.detect(in: string, caret: caret, shortcuts: session.snippetShortcuts) {
        case .openPicker(let range, let query):
            if session.snippetPicker == nil { session.openSnippetPicker(replacing: range, query: query) }
        case .expand(let range, let shortcut):
            session.closeSnippetPicker()
            guard let insertion = session.expansion(forShortcut: shortcut, replacing: range),
                  let text = textView(of: session) else { return }
            insert(insertion, into: text, session: session)
        case nil:
            break
        }
    }

    /// Called after any change or caret move: keeps an open list in step with the text, and closes it when the
    /// trigger is gone.
    static func edited(_ string: String, caret: Int, session: ComposeSession) {
        if session.mentionPicker != nil {
            session.updateMention(in: string, caret: caret, mayOpen: false)
        }
        if session.snippetTriggerRange != nil {
            session.updateSnippetTrigger(SnippetTrigger.pendingQuery(in: string, caret: caret))
        }
    }

    static func insert(_ insertion: ComposeSession.SnippetInsertion, into text: ComposerTextView, session: ComposeSession) {
        let unresolved = text.insert(insertion)
        session.updateBody(text.document)
        session.didInsertSnippet(insertion, unresolved: unresolved)
    }

    /// Inserts a snippet chosen from the list at the cursor, or over the `;;` that opened the list.
    static func choose(_ snippet: SnippetInfo, in session: ComposeSession) {
        if session.snippetPicker == nil || session.snippetTriggerRange == nil { session.openSnippetPicker() }
        session.snippetPicker?.choose(snippet)
    }

    /// What goes in front of the `@` the button types, so the mention starts a word.
    static func mentionPrefix(in text: String, caret: Int) -> String {
        let units = Array(text.utf16)
        guard caret > 0, caret <= units.count else { return "" }
        let previous = units[caret - 1]
        let opens: Set<UInt16> = [0x20, 0x09, 0x0A, 0x0D, 0xA0, 0x28, 0x5B]
        return opens.contains(previous) ? "" : " "
    }

    /// The `@` button: types an `@` at the cursor, and the mention list follows what comes next.
    static func startMention(in session: ComposeSession) {
        guard let text = textView(of: session) else { return }
        _ = text.becomeFirstResponder()
        let prefix = mentionPrefix(in: text.text, caret: text.selectedRange.location)
        text.insertText(prefix + "@")
    }

    /// Puts the two buttons on the keyboard accessory.
    static func install(on formatBar: FormatBarModel, phone: PhoneMail, session: ComposeSession) {
        formatBar.insertSnippet = { phone.presentNested(.snippetPicker(session.id)) }
        formatBar.insertMention = { [weak session] in
            guard let session else { return }
            startMention(in: session)
        }
    }
}
