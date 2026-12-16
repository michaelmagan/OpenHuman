import AppKit
import MailFeatures
import MailRender
import Testing
@testable import MailUIMac

@MainActor
@Suite struct ComposerRewriteKeepsPicturesTests {
    typealias Block = RichTextDocument.Block

    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 600), styleMask: [.titled],
                          backing: .buffered, defer: false)
    let picture = Block.image(InlineImageRef(contentID: "chart@openhuman", width: 40, height: 30))

    init() { window.isReleasedWhenClosed = false }

    func p(_ text: String) -> Block { .paragraph([.text(text, [])]) }

    func editor() -> ComposerTextView {
        let text = ComposerTextView.make()
        text.bridge = AttributedBridge(font: .systemFont(ofSize: 14))
        text.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        window.contentView?.addSubview(text)
        return text
    }

    func draft(_ text: ComposerTextView, _ range: NSRange) throws -> RewriteDraft {
        let part = try #require(text.textStorage?.attributedSubstring(from: range))
        return RewriteDraft(text.bridge.document(part))
    }

    @Test func aRewriteOfTheWholeDraftKeepsThePictureAndOneUndoBringsBackTheOriginal() async throws {
        let text = editor()
        let before = RichTextDocument(blocks: [p("Hi Dana,"), p("Here is the chart."), picture, p("Thanks")])
        text.load(before)
        let original = text.string
        let full = NSRange(location: 0, length: (original as NSString).length)
        let parts = try draft(text, full)
        #expect(parts.text == "Hi Dana,\nHere is the chart.\nThanks")

        let merged = parts.merged("Hello Dana,\nThe chart is below.\nThank you")
        #expect(text.replaceText(in: full, with: merged) != nil)
        #expect(text.document == RichTextDocument(blocks: [p("Hello Dana,"), p("The chart is below."), picture,
                                                           p("Thank you")]), "\(text.document)")

        await runLoopGoesIdle()
        text.undoManager?.undo()
        #expect(text.string == original && text.document == before, "one undo, and the picture is back as it was")
    }

    @Test func aRewriteKeepsBoldAndTheListAndOneUndoBringsBackTheOriginal() async throws {
        let text = editor()
        let before = RichTextDocument(blocks: [
            p("Bring:"), .list(ordered: false, items: [[.paragraph([.text("tickets", .bold)])], [p("snacks")]]),
        ])
        text.load(before)
        #expect(text.document == before)
        let original = text.string
        let full = NSRange(location: 0, length: (original as NSString).length)
        let parts = try draft(text, full)
        #expect(parts.keepsParts && parts.text == "Bring:\n- tickets\n- snacks")

        #expect(text.replaceText(in: full, with: parts.merged("Please bring:\n- tickets\n- some snacks")) != nil)
        #expect(text.document == RichTextDocument(blocks: [
            p("Please bring:"), .list(ordered: false, items: [[.paragraph([.text("tickets", .bold)])], [p("some snacks")]]),
        ]), "\(text.document)")

        await runLoopGoesIdle()
        text.undoManager?.undo()
        #expect(text.string == original && text.document == before, "one undo")
    }

    @Test func aRewriteOfASelectionKeepsThePictureInsideIt() async throws {
        let text = editor()
        let before = RichTextDocument(blocks: [p("Hi Dana,"), p("Here is the chart."), picture, p("Thanks")])
        text.load(before)
        let ns = text.string as NSString
        let start = ns.range(of: "Here is").location
        let selection = NSRange(location: start, length: ns.range(of: "\u{FFFC}").location + 1 - start)
        let parts = try draft(text, selection)
        #expect(parts.text == "Here is the chart." && parts.keepsParts)

        #expect(text.replaceText(in: selection, with: parts.merged("The chart:")) != nil)
        #expect(text.document == RichTextDocument(blocks: [p("Hi Dana,"), p("The chart:"), picture, p("Thanks")]),
                "\(text.document)")

        await runLoopGoesIdle()
        text.undoManager?.undo()
        #expect(text.document == before)
    }
}
