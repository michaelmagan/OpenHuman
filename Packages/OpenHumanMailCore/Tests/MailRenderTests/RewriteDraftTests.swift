import Foundation
import Testing
@testable import MailRender

@Suite struct RewriteDraftTests {
    typealias Block = RichTextDocument.Block

    let chart = Block.image(InlineImageRef(contentID: "chart@openhuman", width: 320, height: 200, alt: "Chart"))
    let photo = Block.image(InlineImageRef(contentID: "photo@openhuman", width: 40, height: 30))
    let plan = URL(string: "https://example.com/plan")!

    func p(_ text: String) -> Block { .paragraph(text.isEmpty ? [] : [.text(text, [])]) }

    @Test func theModelGetsOnlyTheWords() {
        let draft = RewriteDraft(RichTextDocument(blocks: [p("Hi Dana,"), p("Here is the chart."), chart, p("Thanks")]))
        #expect(draft.text == "Hi Dana,\nHere is the chart.\nThanks")
        #expect(!draft.text.contains("\u{FFFC}") && !draft.text.contains("chart@openhuman") && !draft.text.contains("[image"))
        #expect(draft.keepsParts && draft.imageIDs == ["chart@openhuman"])
    }

    @Test func plainWordsNeedNothingKept() {
        let draft = RewriteDraft(RichTextDocument(blocks: [p("One"), p(""), p("Two")]))
        #expect(!draft.keepsParts)
    }

    // Plain text in their place would drop the formatting, so formatted words and lists are kept too
    @Test func formattedWordsAndListsAreKept() {
        #expect(RewriteDraft(RichTextDocument(blocks: [p("One"), .paragraph([.text("bold", .bold)])])).keepsParts)
        #expect(RewriteDraft(RichTextDocument(blocks: [p("One"), .list(ordered: false, items: [[p("two")]])])).keepsParts)
    }

    @Test func aListComesBackAsAList() {
        let draft = RewriteDraft(RichTextDocument(blocks: [.list(ordered: false, items: [[p("one")], [p("two")]])]))
        #expect(draft.text == "- one\n- two")
        #expect(draft.merged("- uno\n- dos").blocks == [.list(ordered: false, items: [[p("uno")], [p("dos")]])])
        #expect(draft.merged("\u{2022} uno\n* dos").blocks == [.list(ordered: false, items: [[p("uno")], [p("dos")]])])
    }

    @Test func formattingInsideAListItemStays() {
        let draft = RewriteDraft(RichTextDocument(blocks: [
            p("Bring:"),
            .list(ordered: false, items: [[.paragraph([.text("Pack the ", []), .text("tickets", .bold)])], [p("Leave early")]]),
        ]))
        #expect(draft.merged("Please bring:\n- Pack the tickets\n- Go early").blocks == [
            p("Please bring:"),
            .list(ordered: false, items: [[.paragraph([.text("Pack the ", []), .text("tickets", .bold)])], [p("Go early")]]),
        ])
    }

    @Test func numberedAndNestedListsKeepTheirShape() {
        let nested = Block.list(ordered: true, items: [[p("apples")], [p("pears")]])
        let draft = RewriteDraft(RichTextDocument(blocks: [
            .list(ordered: false, items: [[p("fruit"), nested], [p("bread")]]),
            .list(ordered: true, items: [[p("call")], [p("write")]], start: 3),
        ]))
        #expect(draft.text == "- fruit\n  1. apples\n  2. pears\n- bread\n3. call\n4. write")
        #expect(draft.merged("- fruit\n  1. green apples\n  2. pears\n- rye bread\n3. phone\n4. write").blocks == [
            .list(ordered: false, items: [[p("fruit"), .list(ordered: true, items: [[p("green apples")], [p("pears")]])],
                                          [p("rye bread")]]),
            .list(ordered: true, items: [[p("phone")], [p("write")]], start: 3),
        ])
    }

    @Test func aLongerItemAndABlankLineBetweenItemsStayInOneList() {
        let draft = RewriteDraft(RichTextDocument(blocks: [.list(ordered: false, items: [[p("one")], [p("two")]])]))
        #expect(draft.merged("- one\n  more on one\n\n- two").blocks == [
            .list(ordered: false, items: [[.paragraph([.text("one", []), .lineBreak, .text("more on one", [])])], [p("two")]]),
        ])
    }

    @Test func aModelThatDropsTheListGivesParagraphs() {
        let draft = RewriteDraft(RichTextDocument(blocks: [.list(ordered: false, items: [[p("one")], [p("two")]])]))
        #expect(draft.merged("One and two.").blocks == [p("One and two.")])
    }

    @Test func dashLinesStayTextWhenTheDraftHadNoList() {
        let draft = RewriteDraft(RichTextDocument(blocks: [.paragraph([.text("See ", []), .link(plan, [.text("the plan", [])])])]))
        #expect(draft.merged("- the plan").blocks == [.paragraph([.text("- ", []), .link(plan, [.text("the plan", [])])])])
    }

    // A selection that starts inside a list item: its first line stays a line of that item, the rest a list
    @Test func aSelectionStartingInsideAListItemContinuesIt() {
        let draft = RewriteDraft(RichTextDocument(blocks: [.list(ordered: true, items: [[p("second half")], [p("third")]],
                                                                 start: 4)]),
                                 startsInsideParagraph: true)
        #expect(draft.text == "second half\n5. third")
        let continued: [Block] = [p("2nd half"), .list(ordered: true, items: [[p("the third")]], start: 5)]
        #expect(draft.merged("2nd half\n5. the third").blocks == continued)
        #expect(draft.merged("- 2nd half\n5. the third").blocks == continued, "a marker on the first line is dropped")
        #expect(RewriteDraft(RichTextDocument(blocks: [.list(ordered: false, items: [[p("half an item")]])]),
                             startsInsideParagraph: true).text == "half an item")
    }

    @Test func aPictureStaysAfterTheLineItFollowed() {
        let draft = RewriteDraft(RichTextDocument(blocks: [p("Hi Dana,"), p("Here is the chart."), chart, p("Thanks")]))
        #expect(draft.merged("Hello Dana,\nThe chart is below.\nThank you").blocks
            == [p("Hello Dana,"), p("The chart is below."), chart, p("Thank you")])
    }

    @Test func blankLinesAroundAPictureComeBack() {
        let draft = RewriteDraft(RichTextDocument(blocks: [p("Hi Dana,"), p(""), chart, p(""), p("Thanks")]))
        #expect(draft.text == "Hi Dana,\n\nThanks", "one blank line where the picture was, not two")
        #expect(draft.merged("Hello Dana,\n\nThank you").blocks == [p("Hello Dana,"), p(""), chart, p(""), p("Thank you")])
    }

    @Test func aPictureFindsItsLineWhenTheLineCountChanges() {
        let draft = RewriteDraft(RichTextDocument(blocks: [
            p("Thanks for meeting today."), p("The revenue chart for the third quarter is below."), chart,
            p("Let me know what you think."), p("Best"),
        ]))
        let merged = draft.merged("Thanks for today.\nThe revenue chart for the third quarter is below.\nBest")
        #expect(merged.blocks == [p("Thanks for today."), p("The revenue chart for the third quarter is below."), chart,
                                  p("Best")])
    }

    @Test func aPictureThatCannotBePlacedGoesBelowTheNewWords() {
        let draft = RewriteDraft(RichTextDocument(blocks: [p("Alpha beta gamma."), chart, p("Delta epsilon.")]))
        #expect(draft.merged("Completely different words.").blocks == [p("Completely different words."), p(""), chart])
    }

    @Test func aModelThatDeletesCopiesOrInventsPlaceholdersCannotMoveOrLoseAPicture() {
        let draft = RewriteDraft(RichTextDocument(blocks: [p("Hi Dana,"), p("Here is the chart."), chart, p("Thanks")]))
        let noisy = "Hi Dana,\n\u{FFFC}\n[image]\nHere it is.\u{FFFC}\n[image: Chart]\n[Photo]\nThanks\n\u{FFFC}"
        let merged = draft.merged(noisy)
        #expect(merged.blocks == [p("Hi Dana,"), p("Here it is."), chart, p("Thanks")], "\(merged.blocks)")
        #expect(merged.inlineImageIDs == ["chart@openhuman"], "each picture exactly once")
        #expect(draft.merged("").blocks == [chart], "an empty answer still keeps the picture")
    }

    @Test func picturesKeepTheirOrder() {
        let draft = RewriteDraft(RichTextDocument(blocks: [p("First line here."), chart, p("Second line here."), photo,
                                                           p("Third line here.")]))
        let merged = draft.merged("Something new.")
        #expect(merged.inlineImageIDs == ["chart@openhuman", "photo@openhuman"])
    }

    @Test func aPictureAtTheTopStaysAtTheTop() {
        let draft = RewriteDraft(RichTextDocument(blocks: [chart, p("Caption words."), p("More words.")]))
        #expect(draft.merged("A caption.").blocks == [chart, p("A caption.")])
    }

    @Test func quotedTextAndATypedSignatureAreKeptWordForWord() {
        let quoted = Block.quote([p("Can you send the deck?")])
        let draft = RewriteDraft(RichTextDocument(blocks: [p("Thanks for this."), quoted, p("Sending it now."), p(""),
                                                           p("-- "), p("Sam")]))
        #expect(draft.text == "Thanks for this.\nSending it now.")
        #expect(draft.merged("Thanks a lot.\nSending the deck now.").blocks
            == [p("Thanks a lot."), quoted, p("Sending the deck now."), p(""), p("-- "), p("Sam")])
    }

    @Test func aLinkStaysOnItsWordsOrGoesBelow() {
        let doc = RichTextDocument(blocks: [.paragraph([.text("See ", []), .link(plan, [.text("the plan", [])]),
                                                        .text(" today.", [])])])
        let draft = RewriteDraft(doc)
        #expect(draft.text == "See the plan today." && draft.keepsParts, "the model never sees the address")
        #expect(draft.merged("Please read the plan today.").blocks
            == [.paragraph([.text("Please read ", []), .link(plan, [.text("the plan", [])]), .text(" today.", [])])])
        #expect(draft.merged("Please read it.").blocks
            == [p("Please read it."), p(""), .paragraph([.link(plan, [.text("the plan", [])])])], "never dropped")
    }

    @Test func aMentionAndBoldWordsComeBackWhereTheirWordsSurvive() {
        let dana = Mention(name: "Dana", email: "dana@example.com")
        let draft = RewriteDraft(RichTextDocument(blocks: [
            .paragraph([.mention(dana), .text(" meet at ", []), .text("noon", .bold), .text(" on Friday.", [])]), chart,
        ]))
        #expect(draft.text == "@Dana meet at noon on Friday.")
        #expect(draft.merged("@Dana, let's meet at noon Friday.").blocks == [
            .paragraph([.mention(dana), .text(", let's meet at ", []), .text("noon", .bold), .text(" Friday.", [])]), chart,
        ])
    }

    @Test func boldWordsOnlyMatchWholeWords() {
        let draft = RewriteDraft(RichTextDocument(blocks: [.paragraph([.text("at", .bold), .text(" once", [])]), chart]))
        #expect(draft.merged("That works").blocks == [p("That works"), chart], "not the 'at' inside 'That'")
    }

    @Test func aPictureInsideAListIsKept() {
        let draft = RewriteDraft(RichTextDocument(blocks: [.list(ordered: false, items: [[p("first"), photo], [p("second")]]),
                                                           p("End.")]))
        #expect(!draft.text.contains("\u{FFFC}") && draft.imageIDs == ["photo@openhuman"])
        #expect(draft.merged("- first one\n- second one\nThe end.").blocks == [
            .list(ordered: false, items: [[p("first one"), photo], [p("second one")]]), p("The end."),
        ], "the picture goes back into its item and the list stays a list")
    }

    @Test func emptyLinesAtTheEdgesOfASelectionStay() {
        let draft = RewriteDraft(RichTextDocument(blocks: [p(""), p("Words here."), chart, p("")]))
        #expect(draft.merged("New words.").blocks == [p(""), p("New words."), chart, p("")])
    }
}
