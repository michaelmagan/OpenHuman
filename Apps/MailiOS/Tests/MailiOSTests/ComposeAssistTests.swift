import Foundation
import MailFakes
import MailFeatures
import MailModel
import MailRender
import OpenHumanCore
import Testing
import UIKit
@testable import OpenHumanMail

private func inlines(_ document: RichTextDocument) -> [RichTextDocument.Inline] {
    document.blocks.flatMap { block -> [RichTextDocument.Inline] in
        if case .paragraph(let inlines) = block { return inlines }
        return []
    }
}

private func marks(of word: String, in document: RichTextDocument) -> RichTextDocument.Marks? {
    for inline in inlines(document) {
        if case .text(let text, let marks) = inline, text.contains(word) { return marks }
    }
    return nil
}

@MainActor
private struct Rig {
    let phone: PhoneMail
    let session: ComposeSession
    let view: ComposerTextView
    let coordinator: ComposerEditorView.Coordinator

    static func make(snippets: [SnippetInfo] = []) async throws -> Rig {
        let corpus = FakeCorpus(mailboxes: FakeCorpus.small.mailboxes, snippets: snippets)
        let phone = await loadedPhone(.fake(corpus: corpus))
        phone.newMessage()
        let session = try #require(phone.composer)
        await untilObserved { session.snippets.count == snippets.count }
        let view = ComposerTextView(bridge: AttributedBridge())
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
        let coordinator = ComposerEditorView.Coordinator(session: session, manager: phone.compose)
        view.delegate = coordinator
        coordinator.attach(view, formatBar: FormatBarModel(), touch: .light)
        coordinator.sync(view)
        coordinator.onTyped = { string, caret in ComposeAssist.typed(string, caret: caret, session: session) }
        coordinator.onEdited = { string, caret in ComposeAssist.edited(string, caret: caret, session: session) }
        return Rig(phone: phone, session: session, view: view, coordinator: coordinator)
    }

    func type(_ text: String) {
        for character in text { view.insertText(String(character)) }
    }
}

private let thanks = SnippetInfo(id: "snippet-thanks", name: "Thanks", shortcut: "thx", bodyHTML: "<b>Thanks</b> for <i>writing</i>")
private let hello = SnippetInfo(id: "snippet-hello", name: "Hello", shortcut: "hello", bodyHTML: "Hello {{first_name}},")

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ComposeAssistTests {
    @Test func aChosenSnippetKeepsItsFormattingInTheBody() async throws {
        let rig = try await Rig.make(snippets: [thanks])
        rig.type("Hi ")
        let snippet = try #require(rig.session.snippets.first)
        ComposeAssist.choose(snippet, in: rig.session)
        #expect(rig.session.pendingSnippet != nil)
        rig.coordinator.sync(rig.view)
        #expect(rig.view.text == "Hi Thanks for writing")
        #expect(marks(of: "Thanks", in: rig.view.document) == .bold)
        #expect(marks(of: "writing", in: rig.view.document) == .italic)
        #expect(rig.session.pendingSnippet == nil)
        #expect(rig.session.document == rig.view.document)
    }

    @Test func typingTheShortcutThenASpaceExpandsTheSnippet() async throws {
        let rig = try await Rig.make(snippets: [thanks])
        rig.type("Hi ;;thx ")
        #expect(rig.view.text == "Hi Thanks for writing")
        #expect(marks(of: "Thanks", in: rig.view.document) == .bold)
        #expect(rig.session.snippetPicker == nil)
        #expect(rig.session.document == rig.view.document)
    }

    @Test func typingTwoSemicolonsOpensTheListAndAShortcutThatIsNotKnownExpandsNothing() async throws {
        let rig = try await Rig.make(snippets: [thanks])
        rig.type("Hi ;;")
        #expect(rig.session.snippetPicker != nil)
        #expect(rig.session.snippetTriggerRange == 3..<5)
        rig.type("nope ")
        #expect(rig.view.text == "Hi ;;nope ")
    }

    @Test func anExpandedSnippetFillsInTheRecipientsName() async throws {
        let rig = try await Rig.make(snippets: [hello])
        rig.session.to.text = "dana@example.test"
        _ = rig.session.to.commitText()
        rig.type(";;hello ")
        #expect(rig.view.text == "Hello Dana,")
    }

    @Test func choosingAContactForAnAtMentionAddsThemToTheRecipients() async throws {
        let rig = try await Rig.make()
        let contact = try #require(try await rig.phone.environment.data
            .contactSuggestions(rig.session.account.id, prefix: "", limit: 5).first)
        let query = String(contact.email.lowercased().prefix(3))
        #expect(!rig.session.to.tokens.contains { $0.email.lowercased() == contact.email.lowercased() })
        rig.type("Hi @" + query)
        await untilObserved {
            rig.session.mentionPicker?.rows.contains { $0.address.email.lowercased() == contact.email.lowercased() } == true
        }
        let picker = try #require(rig.session.mentionPicker)
        let row = try #require(picker.rows.first { $0.address.email.lowercased() == contact.email.lowercased() })
        picker.choose(row)
        #expect(rig.session.to.tokens.contains { $0.email.lowercased() == contact.email.lowercased() })
        #expect(rig.view.text == "Hi " + row.displayName)
    }

    @Test func theAtButtonStartsAMentionAtAWordBoundary() {
        #expect(ComposeAssist.mentionPrefix(in: "", caret: 0) == "")
        #expect(ComposeAssist.mentionPrefix(in: "Hi ", caret: 3) == "")
        #expect(ComposeAssist.mentionPrefix(in: "Hi\n", caret: 3) == "")
        #expect(ComposeAssist.mentionPrefix(in: "Hi", caret: 2) == " ")
    }

    @Test func theSnippetListFindsByNameShortcutAndText() {
        let all = [thanks, hello]
        #expect(SnippetPickerSheet.matching(all, query: "") == all)
        #expect(SnippetPickerSheet.matching(all, query: "thx") == [thanks])
        #expect(SnippetPickerSheet.matching(all, query: "writing") == [thanks])
        #expect(SnippetPickerSheet.matching(all, query: "hel first") == [hello])
        #expect(SnippetPickerSheet.matching(all, query: "zzz").isEmpty)
    }

    @Test func aSnippetBodyKeepsItsFormattingThroughTheEditor() {
        let html = "<p><b>Bold</b> and <i>slanted</i></p><ul><li>one</li><li>two</li></ul>"
        let loaded = SnippetRichBody.document(fromHTML: html)
        let view = ComposerTextView(bridge: AttributedBridge())
        view.load(loaded)
        #expect(view.document == loaded)
        let saved = SnippetRichBody.html(from: view.document)
        #expect(saved.contains("<b>Bold</b>") || saved.contains("<strong>Bold</strong>"))
        #expect(saved.contains("<li>"))
        #expect(SnippetRichBody.document(fromHTML: saved) == loaded)
    }

    @Test func aFormattingBarEditSavesRichHTMLAndAnUntouchedBodyKeepsItsOriginal() async throws {
        let phone = await loadedPhone()
        let model = SnippetSettingsModel(environment: phone.environment)
        model.beginEdit(thanks)
        let draft = try #require(model.draft)
        let original = "<div>original</div>"
        let untouched = SnippetRichBody.snippet(from: draft, document: SnippetRichBody.document(fromHTML: original),
                                                originalHTML: original, edited: false, variables: model.variables)
        #expect(untouched.bodyHTML == original)
        #expect(untouched.shortcut == "thx")
        let document = RichTextDocument(blocks: [.paragraph([.text("Hi ", []), .text("there", .bold)])])
        let changed = SnippetRichBody.snippet(from: draft, document: document, originalHTML: original, edited: true,
                                              variables: model.variables)
        #expect(changed.bodyHTML != original)
        #expect(SnippetRichBody.document(fromHTML: changed.bodyHTML) == document.normalized)
        #expect(SnippetRichBody.plain(from: document) == "Hi there")
    }
}
