import Foundation
import MailModel
import MailRender
import OpenHumanAI
import OpenHumanAITesting
import Testing
@testable import MailFeatures

@MainActor
@Suite(.serialized) struct AIComposerKeepsPartsTests {
    typealias Block = RichTextDocument.Block

    func p(_ text: String) -> Block { .paragraph(text.isEmpty ? [] : [.text(text, [])]) }

    func rewriting(to answer: String) -> ScriptedProvider {
        ScriptedProvider { request, _ in
            request.task == .rewrite ? .text(answer) : FakeAIProvider.cannedScript(request)
        }
    }

    func picture(in session: ComposeSession) throws -> InlineImageRef {
        var ref = try #require(session.addInlineImage(data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
                                                      fileExtension: "png"))
        ref.width = 120
        ref.height = 80
        return ref
    }

    @Test func rewritingTheDraftKeepsThePictureInItsPlaceAndInTheSentMessage() async throws {
        let provider = rewriting(to: "Hello Dana,\nThe chart is below, as promised.\nThank you")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try picture(in: session)
        let before = RichTextDocument(blocks: [p("Hi Dana,"), p("Here is the chart."), .image(ref), p("Thanks")])
        let editor = RichFakeEditor(session: session, document: before)

        let panel = try #require(f.env.ai?.togglePanel(session))
        #expect(panel.scope == .wholeDraft && panel.original == "Hi Dana,\nHere is the chart.\nThanks")
        panel.instruction = "Improve writing"
        panel.submit()
        await eventually { panel.phase == .done }

        let request = try #require(provider.requests.last(where: { $0.task == .rewrite }))
        let sent = (request.untrusted.map(\.text) + request.trusted.map(\.text)).joined(separator: "\n")
        #expect(!sent.contains("\u{FFFC}") && !sent.contains(ref.contentID) && !sent.contains("[image"),
                "the model never sees the picture or a stand-in for it")
        #expect(request.untrusted.contains { $0.kind == .draft && $0.text == "Hi Dana,\nHere is the chart.\nThanks" })

        panel.submit()
        #expect(editor.document.blocks == [p("Hello Dana,"), p("The chart is below, as promised."), .image(ref),
                                           p("Thank you")])
        #expect(editor.edits == 1, "one edit, so one undo")
        #expect(session.document.inlineImageIDs == [ref.contentID])
        let fields = session.assembledFields()
        #expect(fields.attachments.contains { $0.isInline && $0.contentID == ref.contentID },
                "the picture's part still goes out with the message")
        #expect(fields.bodyHTML.contains("cid:"))

        editor.undo()
        #expect(editor.document == before, "undo brings back exactly what was there")
    }

    @Test func rewritingASelectionKeepsThePictureInsideIt() async throws {
        let provider = rewriting(to: "The chart:\nFewer words now.")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try picture(in: session)
        let before = RichTextDocument(blocks: [p("Intro line."), p("Here is the chart."), .image(ref),
                                               p("More words here."), p("Bye")])
        let editor = RichFakeEditor(session: session, document: before)
        let text = editor.editorText as NSString
        let start = text.range(of: "Here is").location
        let end = NSMaxRange(text.range(of: "More words here."))
        editor.selection = start..<end

        let panel = try #require(f.env.ai?.togglePanel(session))
        #expect(panel.scope == .selection && panel.original == "Here is the chart.\nMore words here.")
        panel.instruction = "Shorten"
        panel.submit()
        await eventually { panel.phase == .done }
        panel.submit()
        #expect(editor.document.blocks == [p("Intro line."), p("The chart:"), .image(ref), p("Fewer words now."), p("Bye")])
        editor.undo()
        #expect(editor.document == before)
    }

    @Test func aModelThatCopiesOrMakesUpPictureMarkersStillLeavesOnePictureInPlace() async throws {
        let provider = rewriting(to: "Hello Dana,\n\u{FFFC}\n[image]\nHere it is.\u{FFFC}\n[image: Pasted image]\nThanks\n\u{FFFC}")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try picture(in: session)
        let editor = RichFakeEditor(session: session,
                                    document: RichTextDocument(blocks: [p("Hi Dana,"), p("Here is the chart."), .image(ref),
                                                                        p("Thanks")]))
        let panel = try #require(f.env.ai?.togglePanel(session))
        panel.instruction = "Improve writing"
        panel.submit()
        await eventually { panel.phase == .done }
        panel.submit()
        #expect(editor.document.blocks == [p("Hello Dana,"), p("Here it is."), .image(ref), p("Thanks")])
        #expect(!editor.editorText.contains("[image"))
    }

    @Test func aPictureWhoseLineIsGoneStaysBelowTheNewText() async throws {
        let provider = rewriting(to: "Something else entirely.")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try picture(in: session)
        let editor = RichFakeEditor(session: session,
                                    document: RichTextDocument(blocks: [p("Alpha beta gamma."), .image(ref),
                                                                        p("Delta epsilon.")]))
        let panel = try #require(f.env.ai?.togglePanel(session))
        panel.instruction = "Shorten"
        panel.submit()
        await eventually { panel.phase == .done }
        panel.submit()
        #expect(editor.document.blocks == [p("Something else entirely."), p(""), .image(ref)])
    }

    @Test func writingFromNotesKeepsAPictureAlreadyInTheDraft() async throws {
        let provider = rewriting(to: "Here is the photo from Friday.")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try picture(in: session)
        let editor = RichFakeEditor(session: session, document: RichTextDocument(blocks: [.image(ref)]))
        let panel = try #require(f.env.ai?.togglePanel(session))
        #expect(panel.scope == .notes)
        panel.instruction = "photo from friday"
        panel.submit()
        await eventually { panel.phase == .done }
        panel.submit()
        #expect(editor.document.blocks == [p("Here is the photo from Friday."), .image(ref)])
        #expect(session.assembledFields().attachments.contains { $0.contentID == ref.contentID })
    }

    @Test func quotedTextATypedSignatureAndLinksSurviveARewrite() async throws {
        let provider = rewriting(to: "Thanks a lot.\nThe deck and the plan are ready.")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let plan = try #require(URL(string: "https://example.com/plan"))
        let quoted = Block.quote([p("Can you send the deck?")])
        let editor = RichFakeEditor(session: session, document: RichTextDocument(blocks: [
            p("Thanks for this."), quoted,
            .paragraph([.text("Sending the deck and ", []), .link(plan, [.text("the plan", [])]), .text(".", [])]),
            p(""), p("-- "), p("Sam"),
        ]))
        let panel = try #require(f.env.ai?.togglePanel(session))
        #expect(panel.original == "Thanks for this.\nSending the deck and the plan.", "no quote, signature or address")
        panel.instruction = "Friendlier"
        panel.submit()
        await eventually { panel.phase == .done }
        panel.submit()
        #expect(editor.document.blocks == [
            p("Thanks a lot."), quoted,
            .paragraph([.text("The deck and ", []), .link(plan, [.text("the plan", [])]), .text(" are ready.", [])]),
            p(""), p("-- "), p("Sam"),
        ])
    }

    @Test func insertBelowLeavesThePictureWhereItIs() async throws {
        let provider = rewriting(to: "A second take.")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try picture(in: session)
        let before = RichTextDocument(blocks: [p("First take."), .image(ref)])
        let editor = RichFakeEditor(session: session, document: before)
        let panel = try #require(f.env.ai?.togglePanel(session))
        panel.instruction = "Lengthen"
        panel.submit()
        await eventually { panel.phase == .done }
        panel.insertBelow()
        #expect(editor.document.inlineImageIDs == [ref.contentID])
        #expect(Array(editor.document.blocks.prefix(2)) == before.blocks)
        #expect(editor.editorText.hasSuffix("A second take."))
    }

    @Test func aDraftThatChangedMeanwhileIsCopiedNotOverwritten() async throws {
        let provider = rewriting(to: "New words.")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try picture(in: session)
        let editor = RichFakeEditor(session: session, document: RichTextDocument(blocks: [p("Old words."), .image(ref)]))
        let panel = try #require(f.env.ai?.togglePanel(session))
        panel.instruction = "Shorten"
        panel.submit()
        await eventually { panel.phase == .done }
        let changed = RichTextDocument(blocks: [p("Old words, edited."), .image(ref)])
        editor.load(changed)
        panel.submit()
        #expect(editor.document == changed && f.pasteboard.copied == ["New words."])
    }

    @Test func aBoldWordStaysBoldThroughARewrite() async throws {
        let provider = rewriting(to: "Lunch at noon is fine.")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let before = RichTextDocument(blocks: [.paragraph([.text("Lunch at ", []), .text("noon", .bold), .text(" works.", [])])])
        let editor = RichFakeEditor(session: session, document: before)
        let panel = try #require(f.env.ai?.togglePanel(session))
        #expect(panel.parts != nil)
        panel.instruction = "Improve writing"
        panel.submit()
        await eventually { panel.phase == .done }
        panel.submit()
        #expect(editor.document.blocks == [.paragraph([.text("Lunch at ", []), .text("noon", .bold), .text(" is fine.", [])])])
        #expect(editor.edits == 1 && editor.plainReplacements == 0)
        editor.undo()
        #expect(editor.document == before, "undo brings back exactly what was there")
    }

    @Test func aListStaysAListThroughARewrite() async throws {
        let provider = rewriting(to: "Please bring:\n- tickets\n- some snacks")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let before = RichTextDocument(blocks: [
            p("Bring:"), .list(ordered: false, items: [[.paragraph([.text("tickets", .bold)])], [p("snacks")]]),
        ])
        let editor = RichFakeEditor(session: session, document: before)
        let panel = try #require(f.env.ai?.togglePanel(session))
        #expect(panel.original == "Bring:\n- tickets\n- snacks", "the model sees plain list lines, not editor markers")
        panel.instruction = "Shorten"
        panel.submit()
        await eventually { panel.phase == .done }

        let request = try #require(provider.requests.last(where: { $0.task == .rewrite }))
        #expect(request.untrusted.contains { $0.kind == .draft && $0.text == "Bring:\n- tickets\n- snacks" })

        panel.submit()
        #expect(editor.document.blocks == [
            p("Please bring:"), .list(ordered: false, items: [[.paragraph([.text("tickets", .bold)])], [p("some snacks")]]),
        ])
        #expect(editor.edits == 1 && editor.plainReplacements == 0, "one edit, so one undo")
        editor.undo()
        #expect(editor.document == before)
    }

    @Test func aPlainDraftIsReplacedAsBefore() async throws {
        let provider = rewriting(to: "Short.")
        let f = AIFixture(providers: [provider])
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let editor = RichFakeEditor(session: session, document: RichTextDocument(blocks: [p("A longer sentence here.")]))
        let panel = try #require(f.env.ai?.togglePanel(session))
        #expect(panel.parts == nil)
        panel.instruction = "Shorten"
        panel.submit()
        await eventually { panel.phase == .done }
        panel.submit()
        #expect(editor.document.blocks == [p("Short.")] && editor.plainReplacements == 1)
    }
}

// An editor that keeps formatting and pictures: pictures are one object character, blocks are separated by newlines
@MainActor
final class RichFakeEditor: ComposeTextEditing {
    typealias Block = RichTextDocument.Block

    private(set) var document: RichTextDocument
    var selection: Range<Int>
    private(set) var edits = 0
    private(set) var plainReplacements = 0
    private var undoStack: [RichTextDocument] = []
    weak var session: ComposeSession?

    init(session: ComposeSession, document: RichTextDocument, selection: Range<Int>? = nil) {
        self.document = document
        self.session = session
        let length = (Self.render(document.blocks) as NSString).length
        self.selection = selection ?? length..<length
        session.editor = self
        session.updateBody(document)
    }

    var editorText: String { Self.render(document.blocks) }
    var editorSelection: Range<Int> { selection }

    func load(_ new: RichTextDocument) {
        document = new
        session?.updateBody(new)
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        document = last
        session?.updateBody(last)
    }

    func focusEditor() {}

    func replaceText(in range: Range<Int>, with text: String) -> Bool {
        plainReplacements += 1
        let lines = text.components(separatedBy: "\n").map { Block.paragraph($0.isEmpty ? [] : [.text($0, [])]) }
        return replaceText(in: range, with: RichTextDocument(blocks: lines)) != nil
    }

    func replaceText(in range: Range<Int>, with new: RichTextDocument) -> Range<Int>? {
        let length = (editorText as NSString).length
        guard range.lowerBound >= 0, range.upperBound <= length else { return nil }
        var blocks = document(in: 0..<range.lowerBound)?.blocks ?? []
        var inserted = new.blocks
        if !startsBlock(range.lowerBound), case .paragraph(let a)? = blocks.last, case .paragraph(let b)? = inserted.first {
            blocks[blocks.count - 1] = .paragraph(a + b)
            inserted.removeFirst()
        }
        blocks += inserted
        var rest = document(in: range.upperBound..<length)?.blocks ?? []
        if !endsBlock(range.upperBound), case .paragraph(let a)? = blocks.last, case .paragraph(let b)? = rest.first {
            blocks[blocks.count - 1] = .paragraph(a + b)
            rest.removeFirst()
        }
        blocks += rest
        undoStack.append(document)
        edits += 1
        document = RichTextDocument(blocks: blocks).normalized
        session?.updateBody(document)
        let placed = (Self.render(new.blocks) as NSString).length
        selection = range.lowerBound..<(range.lowerBound + placed)
        return selection
    }

    func document(in range: Range<Int>) -> RichTextDocument? {
        var out: [Block] = []
        var at = 0
        for block in document.blocks {
            let length = (Self.render([block]) as NSString).length
            let span = at..<(at + length)
            at += length + 1
            if length == 0 {
                if range.lowerBound <= span.lowerBound, span.lowerBound < range.upperBound { out.append(block) }
                continue
            }
            let lo = max(span.lowerBound, range.lowerBound), hi = min(span.upperBound, range.upperBound)
            guard lo < hi else { continue }
            if lo == span.lowerBound, hi == span.upperBound {
                out.append(block)
            } else if case .paragraph(let inlines) = block, inlines.count == 1, case .text(let s, let marks) = inlines[0] {
                let part = (s as NSString).substring(with: NSRange(location: lo - span.lowerBound, length: hi - lo))
                out.append(.paragraph([.text(part, marks)]))
            } else {
                out.append(block)
            }
        }
        return RichTextDocument(blocks: out)
    }

    private func startsBlock(_ offset: Int) -> Bool {
        offset == 0 || (editorText as NSString).character(at: offset - 1) == 0x0A
    }

    private func endsBlock(_ offset: Int) -> Bool {
        let text = editorText as NSString
        return offset >= text.length || text.character(at: offset) == 0x0A
    }

    static func render(_ blocks: [Block]) -> String {
        blocks.map { block -> String in
            switch block {
            case .paragraph(let inlines):
                return inlines.map(render).joined()
            case .image:
                return "\u{FFFC}"
            case .quote(let inner):
                return render(inner)
            case .list(_, let items, _):
                return items.map { "• " + render($0) }.joined(separator: "\n")
            }
        }.joined(separator: "\n")
    }

    static func render(_ inline: RichTextDocument.Inline) -> String {
        switch inline {
        case .text(let s, _): s
        case .link(_, let inner): inner.map(render).joined()
        case .lineBreak: "\u{2028}"
        case .mention(let mention): "@" + (mention.name ?? mention.email)
        }
    }
}
