import Foundation
import MailRender
import Testing
@testable import MailFeatures

private final class Level {
    let ordered: Bool
    let start: Int
    init(ordered: Bool, start: Int = 1) {
        self.ordered = ordered
        self.start = start
    }
}

private func paragraph(_ text: String) -> [RichTextDocument.Block] { [.paragraph([.text(text, [])])] }

@Test func inlineImageNamesRoundTripTheContentID() {
    #expect(InlineImageNames.attachmentName(contentID: "a@openhuman", fileExtension: "png") == "a@openhuman.png")
    #expect(InlineImageNames.attachmentName(contentID: "a@openhuman", fileExtension: "") == "a@openhuman")
    #expect(InlineImageNames.contentID(fromAttachmentName: "a@openhuman.png") == "a@openhuman")
    #expect(InlineImageNames.contentID(fromAttachmentName: "") == nil)
    #expect(InlineImageNames.contentID(fromAttachmentName: ".png") == nil)
}

@Test func droppingMarkerSkipsTheTabbedMarker() {
    let ns = "\t•\titem" as NSString
    let whole = NSRange(location: 0, length: ns.length)
    #expect(ComposeListMarkers.droppingMarker(whole, in: ns) == NSRange(location: 3, length: 4))
    let plain = "no marker" as NSString
    let all = NSRange(location: 0, length: plain.length)
    #expect(ComposeListMarkers.droppingMarker(all, in: plain) == all)
}

@Test func groupingNestsEntriesByLevel() {
    let outer = Level(ordered: true, start: 3)
    let inner = Level(ordered: false)
    let entries: [ComposeListGrouping.Entry<Level>] = [
        .init(lists: [outer], content: paragraph("one")),
        .init(lists: [outer, inner], content: paragraph("one a")),
        .init(lists: [outer, inner], content: paragraph("one b")),
        .init(lists: [outer], content: paragraph("two")),
    ]
    let block = ComposeListGrouping.block(entries[...], depth: 0, isOrdered: { $0.ordered }, startingNumber: { $0.start })
    #expect(block == .list(ordered: true, items: [
        paragraph("one") + [.list(ordered: false, items: [paragraph("one a"), paragraph("one b")], start: nil)],
        paragraph("two"),
    ], start: 3))
}

@Test func groupingStartsAnUnorderedListWithoutANumber() {
    let level = Level(ordered: false, start: 5)
    let block = ComposeListGrouping.block([ComposeListGrouping.Entry(lists: [level], content: paragraph("x"))][...],
                                          depth: 0, isOrdered: { $0.ordered }, startingNumber: { $0.start })
    #expect(block == .list(ordered: false, items: [paragraph("x")], start: nil))
}
