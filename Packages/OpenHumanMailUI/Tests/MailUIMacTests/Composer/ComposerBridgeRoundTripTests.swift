import AppKit
import MailRender
import MailTheme
import Testing
@testable import MailUIMac

// Save, reopen and save again: the draft and its HTML come back the same every time
@MainActor
@Suite struct ComposerBridgeRoundTripTests {
    typealias Doc = RichTextDocument
    typealias Block = RichTextDocument.Block

    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 600), styleMask: [.titled],
                          backing: .buffered, defer: false)
    let bridge = AttributedBridge(font: .systemFont(ofSize: 14))

    init() { window.isReleasedWhenClosed = false }

    static func p(_ text: String, _ marks: RichTextDocument.Marks = []) -> Block { .paragraph([.text(text, marks)]) }

    func editor() -> ComposerTextView {
        let text = ComposerTextView.make()
        text.bridge = bridge
        text.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        window.contentView?.addSubview(text)
        return text
    }

    func html(_ document: Doc) -> String { ComposeSerializer.html(document, signature: nil) }

    // Through this bridge, a themed one (a theme change reloads the draft) and the editor's own text storage
    func expectStable(_ document: Doc, sourceLocation: SourceLocation = #_sourceLocation) {
        let expected = document.normalized
        var current = expected
        for bridge in [bridge, AttributedBridge(theme: ThemeTokens.light), bridge] {
            let back = bridge.document(bridge.attributedString(current))
            #expect(back == expected, "\(back)", sourceLocation: sourceLocation)
            #expect(html(back) == html(expected), sourceLocation: sourceLocation)
            current = back
        }
        let text = editor()
        defer { text.removeFromSuperview() }
        text.load(current)
        #expect(text.document == expected, "in the editor: \(text.document)", sourceLocation: sourceLocation)
        text.load(text.document)
        #expect(text.document == expected, "reopened in the editor", sourceLocation: sourceLocation)
    }

    @Test func listsAndNestedListsComeBackAsTheyWere() {
        expectStable(Doc(blocks: [
            .list(ordered: false, items: [[Self.p("one")], [Self.p("two")]]),
            .list(ordered: true, items: [[Self.p("three")], [Self.p("four")]], start: 3),
            .list(ordered: false, items: [
                [Self.p("a"), .list(ordered: true, items: [
                    [Self.p("a1")],
                    [Self.p("a2"), .list(ordered: false, items: [[Self.p("deep")], [Self.p("deeper")]])],
                ])],
                [Self.p("b")],
            ]),
            Self.p("after"),
        ]))
    }

    @Test func anItemThatOpensWithANestedListKeepsBothLevels() {
        let document = Doc(blocks: [
            .list(ordered: false, items: [[.list(ordered: false, items: [[Self.p("x")]])], [Self.p("y")]]),
        ])
        expectStable(document)
        #expect(bridge.attributedString(document).string.hasPrefix("\t•\t\t◦\tx"), "both markers on the first line")
    }

    @Test func textAfterTabsInANestedItemIsNotTakenForAMarker() {
        let document = Doc(blocks: [
            .list(ordered: false, items: [[Self.p("a"), .list(ordered: false, items: [[Self.p("\tnot\ta marker")]])]]),
        ])
        expectStable(document)
    }

    @Test func aListItemWithTwoParagraphsStaysOneItem() {
        let document = Doc(blocks: [
            .list(ordered: false, items: [[Self.p("a"), Self.p("b")], [Self.p("c")]]),
        ])
        expectStable(document)
        #expect(html(bridge.document(bridge.attributedString(document))).components(separatedBy: "<li dir=\"auto\">").count == 3,
                "two items, not three")
        let attributed = bridge.attributedString(document)
        let ns = attributed.string as NSString
        let second = ns.range(of: "b")
        let style = attributed.attribute(.paragraphStyle, at: second.location, effectiveRange: nil) as? NSParagraphStyle
        #expect(style?.firstLineHeadIndent == style?.headIndent && style?.headIndent == AttributedBridge.listIndent,
                "the second paragraph starts under the item's text, not under its bullet")
        expectStable(Doc(blocks: [
            .list(ordered: true, items: [[Self.p("a"), Self.p("\tcolumn\tvalue")], [Self.p("b")]]),
            .quote([.list(ordered: false, items: [[Self.p("q"), Self.p("\tstarts with a tab")]])]),
        ]))
    }

    @Test func aForeignListParagraphThatHangsItsMarkerStartsAnItem() {
        let list = NSTextList(markerFormat: .disc, options: 0)
        let style = NSMutableParagraphStyle()
        style.textLists = [list]
        style.headIndent = 36
        style.firstLineHeadIndent = 0
        let pasted = NSAttributedString(string: "\t\u{F0B7}\tone\n\t\u{F0B7}\ttwo", attributes: [
            .paragraphStyle: style, .font: NSFont.systemFont(ofSize: 14),
        ])
        #expect(bridge.document(pasted) == Doc(blocks: [.list(ordered: false, items: [[Self.p("one")], [Self.p("two")]])]),
                "a word processor's own bullet character still reads as a marker")
    }

    @Test func emptyQuotesAndListsLeaveNoBlankLine() {
        let document = Doc(blocks: [Self.p("a"), .quote([]), .list(ordered: false, items: []), .quote([.quote([])]),
                                    Self.p("b"), .list(ordered: false, items: [[.quote([])], [Self.p("c")]])])
        let back = bridge.document(bridge.attributedString(document))
        #expect(back == Doc(blocks: [Self.p("a"), Self.p("b"), .list(ordered: false, items: [[], [Self.p("c")]])]),
                "\(back)")
        expectStable(back)
    }

    @Test func aListInsideAQuoteStaysAList() {
        let simple = Doc(blocks: [.quote([.list(ordered: false, items: [[Self.p("a")], [Self.p("b")]])])])
        expectStable(simple)
        let back = bridge.document(bridge.attributedString(simple))
        #expect(back == simple, "\(back)")
        #expect(html(back).contains("<ul><li dir=\"auto\">a</li><li dir=\"auto\">b</li></ul>") && !html(back).contains("•"))

        expectStable(Doc(blocks: [
            Self.p("before"),
            .quote([
                Self.p("intro"),
                .list(ordered: true, items: [[Self.p("one")], [Self.p("two"), .list(ordered: false, items: [[Self.p("sub")]])]],
                      start: 3),
                Self.p("outro"),
            ]),
            Self.p("after"),
        ]))
    }

    @Test func aQuoteInsideAListItemKeepsTheListWhole() {
        let document = Doc(blocks: [
            .list(ordered: true, items: [[Self.p("a"), .quote([Self.p("q")])], [Self.p("b")]]),
        ])
        expectStable(document)
        let sent = html(bridge.document(bridge.attributedString(document)))
        #expect(sent.components(separatedBy: "<ol").count == 2, "one numbered list, not restarted: \(sent)")
        expectStable(Doc(blocks: [
            .list(ordered: false, items: [[.quote([Self.p("opens with a quote"), Self.p("second line")])], [Self.p("next")]]),
        ]))
    }

    @Test func nestedQuotesKeepTheirDepth() {
        expectStable(Doc(blocks: [.quote([Self.p("a"), .quote([Self.p("b")])])]))
        expectStable(Doc(blocks: [
            .quote([Self.p("a"), .quote([Self.p("b"), .quote([Self.p("c")])]), Self.p("d")]),
            Self.p("reply"),
        ]))
        expectStable(Doc(blocks: [.quote([.quote([.list(ordered: false, items: [[Self.p("x")], [Self.p("y")]])])])]))
        expectStable(Doc(blocks: [.quote([Self.p("a"), .paragraph([]), Self.p("b")])]))
    }

    @Test func theQuoteMarkerIsTheDepth() throws {
        let attributed = bridge.attributedString(Doc(blocks: [
            .quote([Self.p("one"), .quote([Self.p("two")])]),
            .list(ordered: false, items: [[Self.p("item"), .quote([Self.p("inside")])]]),
        ]))
        let ns = attributed.string as NSString
        func at(_ word: String) -> Int { ns.range(of: word).location }
        #expect(attributed.attribute(AttributedBridge.quoteKey, at: at("one"), effectiveRange: nil) as? Int == 1)
        #expect(attributed.attribute(AttributedBridge.quoteKey, at: at("two"), effectiveRange: nil) as? Int == 2)
        #expect(attributed.attribute(AttributedBridge.quoteKey, at: at("item"), effectiveRange: nil) == nil)
        #expect(attributed.attribute(AttributedBridge.quoteListDepthsKey, at: at("two"), effectiveRange: nil) == nil,
                "a quote around everything needs no list depths")
        #expect(attributed.attribute(AttributedBridge.quoteListDepthsKey, at: at("inside"), effectiveRange: nil) as? [Int]
                == [1], "inside the item of the one list")
        let style = try #require(attributed.attribute(.paragraphStyle, at: at("two"), effectiveRange: nil) as? NSParagraphStyle)
        #expect(style.headIndent == 2 * AttributedBridge.quoteIndent && style.firstLineHeadIndent == style.headIndent)
        let lineBreak = at("one") + 3
        #expect(attributed.attribute(AttributedBridge.quoteKey, at: lineBreak, effectiveRange: nil) as? Int == 1,
                "the line break belongs to the paragraph it ends")

        #expect(AttributedBridge.quoteDepth(nil) == 0)
        #expect(AttributedBridge.quoteDepth(true) == 1, "the editor's own quote toggle")
        #expect(AttributedBridge.quoteDepth(NSNumber(value: true)) == 1)
        #expect(AttributedBridge.quoteDepth(3) == 3)
    }

    @Test func quotingAListInTheEditorSurvivesReopening() {
        let text = editor()
        text.load(Doc(blocks: [.list(ordered: false, items: [[Self.p("a")], [Self.p("b")]])]))
        text.setSelectedRange(NSRange(location: 0, length: (text.string as NSString).length))
        text.toggleQuote()
        let quoted = Doc(blocks: [.quote([.list(ordered: false, items: [[Self.p("a")], [Self.p("b")]])])])
        #expect(text.document == quoted, "\(text.document)")
        expectStable(text.document)
    }

    @Test func picturesKeepTheirSizeOrTheirLackOfOne() {
        let missing = Doc(blocks: [.image(InlineImageRef(contentID: "x"))])
        let back = bridge.document(bridge.attributedString(missing, images: { _ in nil }))
        #expect(back == missing, "no 24 by 24 placeholder size is saved: \(back)")
        #expect(!html(back).contains("width="))

        expectStable(Doc(blocks: [
            .image(InlineImageRef(contentID: "sized@example", width: 320, height: 200, alt: "Chart")),
            .image(InlineImageRef(contentID: "unsized@example", alt: "Photo")),
            .image(InlineImageRef(contentID: "wide@example", width: 300)),
            .list(ordered: false, items: [
                [Self.p("item"), .image(InlineImageRef(contentID: "inline@example", width: 20, height: 10))],
                [.image(InlineImageRef(contentID: "first@example")), Self.p("caption")],
            ]),
            .quote([Self.p("look"), .image(InlineImageRef(contentID: "quoted@example", width: 40, height: 30))]),
        ]))
    }

    @Test func aResizedPlaceholderSavesItsNewSize() throws {
        let attributed = NSMutableAttributedString(attributedString: bridge.attributedString(
            Doc(blocks: [.image(InlineImageRef(contentID: "x"))])))
        let placeholder = try #require(attributed.attribute(.attachment, at: 0, effectiveRange: nil) as? InlineImageAttachment)
        attributed.addAttribute(.attachment, value: placeholder.resized(to: CGSize(width: 50, height: 40)),
                                range: NSRange(location: 0, length: 1))
        #expect(bridge.document(attributed) == Doc(blocks: [.image(InlineImageRef(contentID: "x", width: 50, height: 40))]))
    }

    @Test func linksEmojiAndRightToLeftTextComeBackUnchanged() {
        expectStable(Doc(blocks: [
            .paragraph([.text("See ", []), .link(URL(string: "https://example.com/a?b=c")!, [.text("the ", []),
                                                                                         .text("page", [.bold])]),
                        .text(" or ", []), .link(URL(string: "mailto:someone@example.com")!, [.text("write", [])])]),
            .paragraph([.text("Great ", [.bold]), .text("👍🏽🎉 work", [.bold]), .text(" 👨‍👩‍👧 ", []),
                        .text("done", [.italic])]),
            .paragraph([.text("שלום עולם", [])]),
            .paragraph([.text("مرحبا بالعالم", [.bold])]),
            .paragraph([.text("Mixed ", []), .text("עברית", [.italic]), .text(" and English", []), .lineBreak,
                        .text("next line", [])]),
            .list(ordered: false, items: [[Self.p("פריט ראשון")], [Self.p("🍎 apple")]]),
            .quote([Self.p("ציטוט"), .quote([Self.p("😀")])]),
        ]))
    }

    @Test func aFallbackFontDoesNotAddOrDropMarks() {
        let text = NSMutableAttributedString(string: "a─b", attributes: bridge.attributes([], link: nil))
        let menlo = NSFont(name: "Menlo", size: 14) ?? .monospacedSystemFont(ofSize: 14, weight: .regular)
        text.addAttribute(.font, value: menlo, range: NSRange(location: 1, length: 1))
        #expect(bridge.document(text) == Doc(blocks: [Self.p("a─b")]), "no stray code")

        let bold = NSMutableAttributedString(string: "hi 😀", attributes: bridge.attributes([.bold], link: nil))
        bold.addAttribute(.font, value: NSFont(name: "Apple Color Emoji", size: 14) ?? NSFont.systemFont(ofSize: 14),
                          range: NSRange(location: 3, length: 2))
        #expect(bridge.document(bold) == Doc(blocks: [Self.p("hi 😀", [.bold])]), "the emoji stays bold")

        let typed = editor()
        typed.insertText("a─b", replacementRange: NSRange(location: 0, length: 0))
        #expect(typed.document == Doc(blocks: [Self.p("a─b")]))

        let foreign = NSMutableAttributedString(string: "bold", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
        foreign.append(NSAttributedString(string: "mono", attributes: [
            .font: NSFont(name: "Menlo", size: 14) ?? NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
        ]))
        #expect(bridge.document(foreign) == Doc(blocks: [.paragraph([.text("bold", [.bold]), .text("mono", [.code])])]),
                "a foreign paste is still read from its fonts")
    }

    @Test func boldFromTheFontMenuIsKept() {
        let text = NSMutableAttributedString(string: "plain loud", attributes: bridge.attributes([], link: nil))
        let loud = NSRange(location: 6, length: 4)
        let font = text.attribute(.font, at: loud.location, effectiveRange: nil) as? NSFont ?? bridge.font
        text.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask), range: loud)
        #expect(bridge.document(text) == Doc(blocks: [.paragraph([.text("plain ", []), .text("loud", [.bold])])]),
                "same family, so the font's weight is the user's")
        #expect(AttributedBridge.marks(text.attributes(at: loud.location, effectiveRange: nil)) == [.bold],
                "and the format bar shows it")

        let bold = NSMutableAttributedString(string: "quiet", attributes: bridge.attributes([.bold], link: nil))
        let boldFont = bold.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? bridge.font
        bold.addAttribute(.font, value: NSFontManager.shared.convert(boldFont, toNotHaveTrait: .boldFontMask),
                          range: NSRange(location: 0, length: 5))
        #expect(bridge.document(bold) == Doc(blocks: [Self.p("quiet")]), "and so is taking it away")
    }

    @Test func paragraphsSplitAtEachBreakAsBefore() {
        let ns = "a\r\nb\u{2029}c\n" as NSString
        #expect(AttributedBridge.paragraphRanges(in: ns).map { ns.substring(with: $0) } == ["a", "", "b", "c", ""])
        #expect(AttributedBridge.paragraphRanges(in: "" as NSString) == [NSRange(location: 0, length: 0)])
        #expect(AttributedBridge.paragraphRanges(in: "x\u{2028}y" as NSString).count == 1, "a line break is not a paragraph")
    }
}
