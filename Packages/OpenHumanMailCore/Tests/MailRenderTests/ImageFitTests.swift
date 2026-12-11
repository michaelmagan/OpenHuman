import Foundation
import Testing
@testable import MailRender

@Suite struct ImageFitTests {
    func body(_ html: String) -> String {
        HTMLSanitizer.sanitize(html, options: SanitizerOptions()).bodyHTML
    }

    func style(_ html: String) -> String {
        let out = body(html)
        guard let start = out.range(of: "style=\"") else { return "" }
        return String(out[start.upperBound...].prefix { $0 != "\"" })
    }

    @Test func aMaxWidthOfNoneGivesWayToTheReadersCap() {
        let css = style("<img src=\"cid:wide@example\" style=\"max-width:none;width:1200px\">")
        #expect(!css.contains("max-width"), "\(css)")
        #expect(css.contains("width:1200px"), "the asked width stays; the reader's max-width shrinks it: \(css)")
    }

    @Test func aFixedMaxOrMinWidthIsNeverWiderThanThePane() {
        #expect(style("<img src=\"cid:a@example\" style=\"max-width:1400px\">") == "max-width:min(100%, 1400px)")
        #expect(style("<img src=\"cid:a@example\" style=\"min-width:900px\">") == "min-width:min(100%, 900px)")
        let important = style("<img src=\"cid:a@example\" style=\"max-width:1400px !important\">")
        #expect(important.hasPrefix("max-width:min(100%, 1400px)") && important.contains("!important"), "\(important)")
    }

    @Test func anOutlookPictureKeepsItsShapeWhenItShrinks() {
        let css = style("<p class=\"MsoNormal\"><img width=\"1200\" height=\"800\" style=\"width:12.5in;height:8.3333in\" "
            + "src=\"cid:image001.png@01DA0000.00000000\"></p>")
        #expect(css.contains("width:12.5in"), "\(css)")
        #expect(css.contains("height:auto"), "a fixed height would stretch it once the width is capped: \(css)")
        #expect(css.contains("aspect-ratio:1200 / 800"), "\(css)")
        #expect(!css.contains("8.3333in"), "\(css)")
    }

    @Test func aWidthAttributeAndAnInlineHeightGiveTheShape() {
        let css = style("<img src=\"cid:a@example\" width=\"960\" style=\"height:540px\">")
        #expect(css == "height:auto;aspect-ratio:960 / 540", "\(css)")
    }

    @Test func smallIconsAndSpacersKeepTheirSize() {
        #expect(style("<img src=\"cid:icon@example\" style=\"width:16px;height:16px\">")
            == "width:16px;height:auto;aspect-ratio:16 / 16", "16 by 16 when there is room, as before")
        #expect(style("<img src=\"cid:icon@example\" style=\"height:20px\">") == "height:20px",
                "a height alone gives no shape to follow")
        #expect(style("<img src=\"cid:icon@example\" style=\"max-width:40px\">") == "max-width:min(100%, 40px)")
        #expect(style("<img src=\"cid:bar@example\" style=\"width:100%;height:4px\">") == "width:100%;height:4px",
                "a width in percent gives no shape either")
        #expect(body("<img src=\"cid:plain@example\" width=\"600\" height=\"24\">")
            == "<img src=\"ohcid:plain@example\" width=\"600\" height=\"24\">", "attributes alone are left to the reader's CSS")
    }

    @Test func picturesInTablesAndQuotesAreFittedToo() {
        let table = body("<table width=\"1200\"><tr><td><img src=\"cid:t@example\" style=\"max-width:none;width:1100px;"
            + "height:550px\"></td></tr></table>")
        #expect(table.contains("style=\"width:1100px;height:auto;aspect-ratio:1100 / 550\""), "\(table)")
        let quote = body("<blockquote type=\"cite\"><img src=\"cid:q@example\" style=\"min-width:800px\"></blockquote>")
        #expect(quote.contains("min-width:min(100%, 800px)"), "\(quote)")
    }

    @Test func otherElementsAreLeftAlone() {
        let css = style("<div style=\"max-width:none;min-width:900px;width:900px;height:300px\">x</div>")
        #expect(css.contains("max-width:none") && css.contains("min-width:900px") && css.contains("height:300px")
                    && !css.contains("aspect-ratio"), "\(css)")
    }

    @Test func trackingPixelsAreStillDropped() {
        let out = body("<p>Hi</p><img src=\"cid:p@example\" style=\"width:1px;height:1px\">")
        #expect(!out.contains("<img"), "\(out)")
    }
}
