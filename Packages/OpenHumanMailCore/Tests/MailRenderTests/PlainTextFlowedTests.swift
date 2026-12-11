import Foundation
import MailModel
import Testing
@testable import MailRender

@Test func flowedLinesJoinAndStuffingIsRemoved() {
    let text = "This is a long \r\nparagraph that was \r\nwrapped.\r\n\r\n> Quoted soft \r\n> broken line.\r\n>> Deeper\r\n From the start\r\n-- \r\nSig \r\nline"
    let doc = PlainTextDocument.parse(text, format: .flowed(delSp: false))
    #expect(doc.blocks == [
        .body("This is a long paragraph that was wrapped."),
        .quote("Quoted soft broken line.", depth: 1),
        .quote("Deeper", depth: 2),
        .body("From the start"),
        .signature("Sig line"),
    ])
}

@Test func flowedDelSpRemovesTheSoftSpace() {
    let doc = PlainTextDocument.parse("日本語の長い \n文章です。", format: .flowed(delSp: true))
    #expect(doc.blocks == [.body("日本語の長い文章です。")])
}

@Test func flowedDoesNotJoinAcrossQuoteDepth() {
    let doc = PlainTextDocument.parse("> a \nb", format: .flowed(delSp: false))
    #expect(doc.blocks == [.quote("a ", depth: 1), .body("b")])
}

@Test func fixedTextKeepsLineBreaks() {
    #expect(PlainTextDocument.parse("a \nb").blocks == [.body("a \nb")])
}

@Test func signatureKeepsItsLinesVerbatim() {
    #expect(PlainTextDocument.parse("Hi\n-- \n> not a quote\nSam").blocks == [.body("Hi"), .signature("> not a quote\nSam")])
}

@Test func hugePlainTextIsCut() {
    let doc = PlainTextDocument.parse(String(repeating: "line\n", count: 100), maxBytes: 50)
    #expect(doc.blocks.map(\.text).joined().count <= 50)
}

@Test func plainTextWithNULAndControlsParses() {
    let doc = PlainTextDocument.parse("a\u{0}b\u{7}c\n> q\u{0}")
    #expect(doc.blocks.count == 2)
}

@Test func firstStrongCharacterSetsTheDirection() {
    #expect(TextDirection.firstStrong(in: "שלום Dana") == .rightToLeft)
    #expect(TextDirection.firstStrong(in: "123, مرحبا") == .rightToLeft)
    #expect(TextDirection.firstStrong(in: "Hello שלום") == .leftToRight)
    #expect(TextDirection.firstStrong(in: "\u{200F}x") == .rightToLeft)
    #expect(TextDirection.firstStrong(in: "123 !?") == nil)
}

@Test func extractorDropsQuotesAttributionAndSignature() {
    let plain = "Thanks, that works.\n\nOn Tue, Oct 7, Dana wrote:\n> Can you check the numbers?\n> -- \n-- \nSam"
    #expect(PlainTextExtractor.extract(MessageContent(html: nil, text: plain)) == "Thanks, that works.")
    let outlook = "Approved.\n\n-----Original Message-----\nFrom: Felix\nSent: Thursday\nSubject: Order\n\nPlease approve."
    #expect(PlainTextExtractor.extract(MessageContent(html: nil, text: outlook)) == "Approved.")
    let header = "Sure.\n\nFrom: Felix <f@example.com>\nSent: Thursday\nTo: me\nSubject: Order\n\nold"
    #expect(PlainTextExtractor.extract(MessageContent(html: nil, text: header)) == "Sure.")
}

@Test func extractorReadsHTMLWithoutHiddenContent() {
    let html = """
        <style>.x{}</style><script>ignore()</script><div>Hello <b>team</b>,</div><div><br></div><div>Two items:</div>
        <ul><li>first</li><li>second</li></ul><div class="gmail_signature">Sam</div>
        <div class="gmail_quote"><div class="gmail_attr">On Tue, Dana wrote:</div><blockquote>old text</blockquote></div>
        """
    #expect(PlainTextExtractor.extract(MessageContent(html: html, text: "fallback")) == "Hello team,\n\nTwo items:\n- first\n- second")
}

@Test func extractorKeepsNewsletterTextAndImageAlt() {
    let html = """
        <html><head><style>.headline { color: #123456 }</style></head>
        <body style="background-color:#ffffff" class="newsletter">
        <style>.copy { font-weight: bold }</style><meta name="color-scheme" content="light dark">
        <div HIDDEN style="background:url(https://img.example.com/paper)"><p>Hidden preheader</p>
        <img src="https://img.example.com/track/open" alt="Hidden tracker"></div>
        <div style="font-size:0;opacity:0"><span>Hidden by style</span></div>
        <p class="headline"><a href="https://news.example.com/story" style="color:#123456"> Weekly&nbsp; news </a></p>
        <p class="copy" style="display:none">The weekly digest</p>
        <div style="height:20px">&nbsp;</div>
        <p>Chart: <img src="https://img.example.com/chart" width="320" height="120" alt=" Chart   preview "><img
        src="https://img.example.com/pixel" width="1" height="1" alt="Pixel"><img
        src="https://img.example.com/track/open" alt="Tracker"></p>
        </body></html>
        """
    let expected = "Weekly news\nThe weekly digest\nChart: Chart preview"
    #expect(PlainTextExtractor.text(fromHTML: html, keepQuotes: false) == expected)
    #expect(PlainTextExtractor.text(fromHTML: html, keepQuotes: true) == expected)
    let extracted = PlainTextExtractor.extract(MessageContent(html: html, text: nil))
    #expect(extracted == expected)
    #expect(extracted.split(separator: "\n").first == "Weekly news")
    let walker = HTMLSanitizer.Walker.collect(html, purpose: .text)
    #expect(walker.stylesheets.isEmpty)
    #expect(walker.elements.allSatisfy { $0.attributes.isEmpty && $0.style.isEmpty && !$0.isLink && !$0.hasDirectText })
}

@Test func extractorPreservesQuoteSignatureAndForwardedBoundaries() {
    let html = "<p>Current reply</p>"
        + "<div class='mail GMAIL_QUOTE'><div>On Tuesday, Pat wrote:</div><blockquote type='cite'><p>Gmail history</p></blockquote></div>"
        + "<pre class='moz-signature'>-- \r\nSam</pre>"
        + "<p>Begin forwarded message:</p><blockquote type='cite'><p>Forwarded text</p></blockquote>"
        + "<div ID='divRplyFwdMsg'>From: Pat</div><p>Outlook history</p>"
    #expect(PlainTextExtractor.text(fromHTML: html, keepQuotes: false) == "Current reply\nBegin forwarded message:\nForwarded text")
    #expect(PlainTextExtractor.text(fromHTML: html, keepQuotes: true) == """
        Current reply
        On Tuesday, Pat wrote:
        Gmail history
        --
        Sam
        Begin forwarded message:
        Forwarded text
        From: Pat
        Outlook history
        """)
}

@Test func extractorPreservesTextFromMalformedListsAndPreformattedUnicode() {
    let html = "<p>Cafe\u{301}\r\n\t👩🏽‍💻</p><pre>one  two\r\n\t三</pre><ul><li>alpha<li>βeta</ul><div>Last &amp; final</div>"
    let expected = "Cafe\u{301} 👩🏽‍💻\none two\n\t三\n- alpha\n- βeta\nLast & final"
    #expect(PlainTextExtractor.text(fromHTML: html, keepQuotes: false).utf8.elementsEqual(expected.utf8))
    #expect(PlainTextExtractor.text(fromHTML: html, keepQuotes: true).utf8.elementsEqual(expected.utf8))
}

@Test(arguments: [
    "-----Original Message-----",
    "From: Pat\r\nDate: Tuesday\r\nSubject: Status",
])
func extractorStopsAtOutlookHistoryAcrossPlainBodyBlocks(_ marker: String) {
    let plain = "Opening\r\n> First quote\r\nOwned reply\r\nOn Tuesday, Pat wrote:\r\n\(marker)\r\n> Old quote\r\nOld reply"
    #expect(PlainTextExtractor.text(fromPlain: plain) == "Opening\n\nOwned reply")
}

@Test func extractorLimitsLength() {
    let long = String(repeating: "word ", count: 10_000)
    let out = PlainTextExtractor.extract(MessageContent(html: nil, text: long), maxCharacters: 100)
    #expect(out.count <= 100 && out.hasSuffix("word"))
}

@Test(arguments: [Int.min, -1, 0])
func extractorReturnsEmptyForNonpositiveLimits(_ limit: Int) {
    #expect(PlainTextExtractor.extract(MessageContent(html: "<p>HTML reply</p>", text: "Fallback"),
                                       maxCharacters: limit).isEmpty)
    #expect(PlainTextExtractor.extract(MessageContent(html: nil, text: "Plain reply"),
                                       maxCharacters: limit).isEmpty)
}

@Test func extractorLimitsAtGraphemeAndWordBoundaries() {
    let text = "👩🏽‍💻e\u{301} ok onward"
    let content = MessageContent(html: "<p>\(text)</p>", text: nil)
    #expect(PlainTextExtractor.extract(content, maxCharacters: text.count).utf8.elementsEqual(text.utf8))
    #expect(PlainTextExtractor.extract(content, maxCharacters: 7) == "👩🏽‍💻e\u{301} ok")
    #expect(PlainTextExtractor.extract(content, maxCharacters: 1) == "👩🏽‍💻")
}

@Test func extractorOnEveryFixtureHasNoMarkup() {
    for fixture in EmailFixture.all {
        let text = PlainTextExtractor.extract(MessageContent(html: fixture.html, text: nil))
        #expect(!text.contains("<script") && !text.contains("alert(") && !text.contains("{"), "\(fixture.name): \(text.prefix(200))")
    }
}
