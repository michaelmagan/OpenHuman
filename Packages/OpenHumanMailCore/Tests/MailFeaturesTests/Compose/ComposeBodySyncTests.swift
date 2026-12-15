import Foundation
import MailFakes
import MailModel
import MailRender
import OpenHumanCore
import Testing
@testable import MailFeatures

// An editor that owns a formatted body and counts every time the session converts it
@MainActor
private final class CountingEditor: ComposeTextEditing {
    private(set) var body: RichTextDocument
    private(set) var reads = 0
    weak var session: ComposeSession?

    init(session: ComposeSession, body: RichTextDocument = RichTextDocument()) {
        self.body = body
        self.session = session
        session.editor = self
    }

    var editorDocument: RichTextDocument? {
        reads += 1
        return body
    }

    var editorText: String { ComposeSerializer.plainText(body, signature: nil) }
    var editorIsEmpty: Bool { body.blocks.isEmpty }
    var editorSelection: Range<Int> { 0..<0 }
    func replaceText(in range: Range<Int>, with text: String) -> Bool { false }
    func focusEditor() {}

    // One keystroke at the end of the last paragraph, reported the way the Mac editor reports typing
    func type(_ typed: String) {
        for character in typed {
            var blocks = body.blocks
            if case .paragraph(var runs)? = blocks.last {
                if case .text(let earlier, let marks)? = runs.last, marks.isEmpty {
                    runs[runs.count - 1] = .text(earlier + String(character), marks)
                } else {
                    runs.append(.text(String(character), []))
                }
                blocks[blocks.count - 1] = .paragraph(runs)
            } else {
                blocks.append(.paragraph([.text(String(character), [])]))
            }
            body = RichTextDocument(blocks: blocks)
            session?.bodyEdited(in: self)
        }
    }

    func clear() {
        body = RichTextDocument()
        session?.bodyEdited(in: self)
    }

    // A change notice that leaves the body as it was, such as a formatting command with nothing selected
    func touch() { session?.bodyEdited(in: self) }
}

@MainActor
@Suite(.serialized) struct ComposeBodySyncTests {
    static let paragraphs = 2_000

    static var longDraft: RichTextDocument {
        RichTextDocument(blocks: (0..<paragraphs).map { .paragraph([.text("Paragraph \($0) of a long draft.", [])]) })
    }

    // Only reads convert the body: the timer that syncs after a pause never fires inside these tests
    private func fixture() async -> ComposeFixture {
        let f = ComposeFixture()
        f.compose.timing.bodySyncDelay = .seconds(3_600)
        await f.loaded()
        return f
    }

    @Test func aBurstOfTypingInALongDraftConvertsTheBodyOnceWhenItIsRead() async throws {
        let f = await fixture()
        let session = try #require(f.compose.openNew(placement: .modal))
        let editor = CountingEditor(session: session, body: Self.longDraft)
        session.updateBody(editor.body)
        let typed = "Thanks, see you Thursday at ten."

        editor.type(typed)

        #expect(editor.reads == 0, "typing \(typed.count) characters converted the body \(editor.reads) times")
        #expect(!session.isBodyEmpty)
        #expect(session.document == editor.body, "a read brings in every keystroke")
        #expect(editor.reads == 1)
        #expect(session.plainText.hasSuffix(typed) && session.hasUserEdits)
        #expect(editor.reads == 1, "nothing new was typed, so nothing is converted again")
    }

    @Test func saveSendAndCloseCarryTheLastKeystrokeAndThePictures() async throws {
        let f = await fixture()
        let session = try #require(f.compose.openNew(placement: .modal))
        session.to.text = "Dana Ruiz <dana@acme.example>,"
        let ref = try #require(session.addInlineImage(data: Data([0x89, 0x50, 0x4E, 0x47]), fileExtension: "png"))
        let editor = CountingEditor(session: session, body: RichTextDocument(blocks: [
            .paragraph([.text("Chart below", [])]), .image(ref), .paragraph([]),
        ]))

        editor.type("Saved part")
        #expect(editor.reads == 0)
        #expect(await session.save())
        #expect(editor.reads == 1)
        let key = try #require(session.draftKey)
        let saved = try #require(await f.draftRow(key))
        #expect(saved.fields.bodyText?.contains("Saved part") == true)
        #expect(saved.fields.bodyHTML.contains("cid:\(ref.contentID)"))
        #expect(saved.fields.attachments.map(\.contentID) == [ref.contentID])

        editor.type(" and sent part")
        #expect(editor.reads == 1)
        let outgoing = session.assembledFields()
        #expect(editor.reads == 2)
        #expect(outgoing.bodyText?.contains("Saved part and sent part") == true)
        #expect(outgoing.bodyHTML.contains("cid:\(ref.contentID)") && outgoing.attachments.map(\.contentID) == [ref.contentID])

        editor.type(", closed")
        f.compose.close(session)
        await f.compose.settle()
        #expect(editor.reads == 3)
        let closed = try #require(await f.draftRow(key))
        #expect(closed.fields.bodyText?.contains("Saved part and sent part, closed") == true)
        #expect(closed.fields.bodyHTML.contains("cid:\(ref.contentID)"))
    }

    @Test func theAIPromptAndPlainTextModeSeeTheLatestText() async throws {
        let f = await fixture()
        let session = try #require(f.compose.openNew(placement: .modal))
        let editor = CountingEditor(session: session)

        editor.type("Rewrite me")
        #expect(session.plainText == "Rewrite me", "what AI rewrite, shorten and improve are given")
        editor.type(" please")
        session.setPlainText(true)
        #expect(session.plainText == "Rewrite me please" && session.isPlainText)
        #expect(editor.reads == 2)
    }

    @Test func aChangeNoticeThatLeavesTheBodyEmptyIsNoEdit() async throws {
        let f = await fixture()
        let session = try #require(f.compose.openNew(placement: .modal))
        let editor = CountingEditor(session: session)

        editor.touch()
        #expect(!session.hasUserEdits, "an unchanged body is not an edit, so closing saves nothing")
        f.compose.close(session)
        await f.compose.settle()
        #expect(session.draftKey == nil)
        #expect(!f.recorder.calls.contains("createDraft"))
    }

    @Test func emptinessFollowsTypingWithoutReadingTheBody() async throws {
        let f = await fixture()
        let session = try #require(f.compose.openNew(placement: .modal))
        let editor = CountingEditor(session: session)
        #expect(session.isBodyEmpty)

        editor.type("H")
        #expect(!session.isBodyEmpty)
        editor.clear()
        #expect(session.isBodyEmpty)
        #expect(editor.reads == 0)
    }

    @Test func aReplacedBodyDropsTypingThatWasNotReadYet() async throws {
        let f = await fixture()
        let session = try #require(f.compose.openNew(placement: .modal))
        let editor = CountingEditor(session: session)

        editor.type("Typed")
        session.updateBody(doc("Put in by a command"))
        #expect(session.plainText == "Put in by a command")
        #expect(editor.reads == 0, "the body given directly wins; the editor already shows it")
    }

    @Test func typingIsReadOnceItPauses() async throws {
        let f = ComposeFixture()
        f.compose.timing.bodySyncDelay = .zero
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let editor = CountingEditor(session: session)

        editor.type("Paused")
        #expect(editor.reads == 0)
        await soon { editor.reads == 1 }
        #expect(session.hasUserEdits && session.plainText == "Paused" && editor.reads == 1)
    }
}
