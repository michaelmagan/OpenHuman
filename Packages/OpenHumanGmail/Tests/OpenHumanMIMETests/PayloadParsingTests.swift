import Foundation
import OpenHumanCore
import Testing
@testable import OpenHumanMIME

@Suite struct HeaderAndAddressTests {
    @Test func rfc2047() {
        #expect(HeaderDecoder.decode("=?UTF-8?B?w6l0w6k=?=") == "été")
        #expect(HeaderDecoder.decode("=?iso-8859-1?Q?caf=E9_cr=E8me?=") == "café crème")
        #expect(HeaderDecoder.decode("=?UTF-8?Q?a?= =?UTF-8?Q?b?=") == "ab")
        #expect(HeaderDecoder.decode("Re: =?UTF-8?Q?r=C3=A9union?= today") == "Re: réunion today")
        #expect(HeaderDecoder.decode("=?UTF-8?X?bad?=") == "=?UTF-8?X?bad?=")
        #expect(HeaderDecoder.decode("plain subject") == "plain subject")
        #expect(HeaderDecoder.decode(HeaderDecoder.decode("=?UTF-8?B?w6l0w6k=?=")) == "été")
    }

    @Test func addressLists() {
        let raw = #"Alice Smith <alice@example.com>, "Doe, John" <john@example.com>, bob@example.com (Bob B), undisclosed-recipients:;"#
        let parsed = AddressParser.parseList(raw)
        #expect(parsed.addresses == [EmailAddress(name: "Alice Smith", email: "alice@example.com"),
                                     EmailAddress(name: "Doe, John", email: "john@example.com"),
                                     EmailAddress(name: "Bob B", email: "bob@example.com")])
        #expect(AddressParser.parseList("Smith, Jane <jane@example.com>").addresses
                == [EmailAddress(name: "Smith, Jane", email: "jane@example.com")])
        #expect(AddressParser.parseList("=?UTF-8?Q?Ren=C3=A9?= <rene@example.com>").addresses.first?.name == "René")
        #expect(AddressParser.parseList("team: a@example.com, b@example.com;, c@example.com").addresses.map(\.email)
                == ["a@example.com", "b@example.com", "c@example.com"])
        #expect(AddressParser.parseList("<only@example.com>").addresses == [EmailAddress(email: "only@example.com")])
        let broken = AddressParser.parseList("not an address")
        #expect(broken.addresses.isEmpty && !broken.warnings.isEmpty)
    }

    @Test func dates() {
        let expected = Date(timeIntervalSince1970: 1_057_049_557)
        for value in ["Tue, 1 Jul 2003 10:52:37 +0200", "1 Jul 2003 10:52:37 +0200", "Tue, 01 Jul 2003 08:52:37 GMT",
                      "Tue, 1 Jul 2003 08:52:37 +0000 (UTC)", "Tue,  1 Jul 03 10:52:37 +0200"] {
            #expect(MIMEDate.parse(value) == expected, "\(value)")
        }
        #expect(MIMEDate.parse("yesterday") == nil)
    }

    @Test func messageIDs() {
        #expect(HeaderDecoder.messageIDs("<a@x> <b@y>\r\n <c@z>") == ["<a@x>", "<b@y>", "<c@z>"])
        #expect(HeaderDecoder.messageIDs("bare@id") == ["bare@id"])
        #expect(HeaderDecoder.messageIDs("a@x\r\nb@y") == ["a@x", "b@y"])
    }

    @Test func charsets() {
        #expect(CharsetDecoder.decode(Data([0x63, 0x61, 0x66, 0xE9]), declaredCharset: "ISO-8859-1") == ("café", nil))
        #expect(CharsetDecoder.decode(Data("é".utf8), declaredCharset: "\"utf8\"") == ("é", nil))
        let mislabeled = CharsetDecoder.decode(Data([0x80]), declaredCharset: "us-ascii")
        #expect(mislabeled.text == "€" && mislabeled.warning != nil)
        let unknown = CharsetDecoder.decode(Data("ok".utf8), declaredCharset: "x-made-up")
        #expect(unknown.text == "ok" && unknown.warning != nil)
        #expect(CharsetDecoder.decode(Data([0xFF, 0xFE, 0x41]), declaredCharset: nil).warning != nil)
    }

    @Test func htmlToText() {
        let html = "<html><head><title>t</title><style>p{}</style></head><body><p>Hello&nbsp;<b>world</b> &amp; co</p>"
            + "<script>alert(1)</script><!-- note --><div>Line&#33;</div><br>Tail &#x263A;</body></html>"
        #expect(HTMLText.extract(html) == "Hello world & co\nLine!\nTail ☺")
        #expect(HTMLText.extract("<p>abcdef</p>", maxBytes: 3) == "abc")
    }

    @Test func htmlToTextSkipsHiddenContent() {
        let html = "<p>Hi</p><div style=\"display: none !important\">PRE<div>inner</div>still</div><span hidden>X</span>"
            + "<p style=\"opacity:0\">Y</p><p style=\"max-height:0px;overflow:hidden\">Z</p><p>Bye</p>"
        #expect(HTMLText.extract(html) == "Hi\nBye")
        #expect(HTMLText.extract("<div style=\"font-size:0\"><span style=\"font-size:14px\">Kept</span></div>") == "Kept")
        #expect(HTMLText.extract("<input type=\"hidden\" value=\"v\">Text") == "Text")
        #expect(HTMLText.extract("<p style=\"display:none\">secret<p>shown") == "shown")
        #expect(HTMLText.extract("<div><span style=\"display:none\">secret</div>after") == "after")
        #expect(HTMLText.extract("<p style=\"max-height:0\">overflows</p>") == "overflows")
    }

    @Test func htmlToTextDecodesNamedEntities() {
        #expect(HTMLText.extract("<p>caf&eacute; &Eacute;t&eacute; &euro;5 &trade; co&shy;operate &szlig; &auml;</p>")
            == "café Été €5 ™ cooperate ß ä")
        #expect(HTMLText.extract("&notanentity; &EACUTE;") == "&notanentity; &EACUTE;")
        #expect(HTMLText.extract("&lang;x&rang; co&#173;op&#xAD;erate") == "\u{27E8}x\u{27E9} cooperate")
        #expect(!HTMLText.hasVisibleText("<p>&#173;&#xad;</p>"))
    }

    @Test func aBodyWithoutAClosingHeadTagIsVisible() {
        let html = "<html><head><title>Q3 report</title><body><h1>Q3 numbers</h1><p>Revenue is up 12%.</p></body></html>"
        #expect(HTMLText.hasVisibleText(html))
        #expect(HTMLText.extract(html) == "Q3 numbers\nRevenue is up 12%.")
        #expect(HTMLText.extract("<head><meta charset=utf-8><style>p{}</style><div>Shown</div>") == "Shown")
        #expect(!HTMLText.hasVisibleText("<head><title>Only a title</title><link rel=x>"))
    }

    @Test func markupInsideAHeadStyleOrScriptDoesNotEndTheHead() {
        #expect(HTMLText.extract("<head><style>/* <p> */ .x{color:red}</style></head><body><p>Real</p>") == "Real")
        let jsonLD = "<script type=\"application/ld+json\">{\"name\":\"<b>Order 42</b> shipped\"}</script>"
        #expect(HTMLText.extract("<head>" + jsonLD + "</head><body><p>Thanks</p>") == "Thanks")
        #expect(HTMLText.extract("<head>" + jsonLD + "<body><p>Thanks</p>") == "Thanks")
        #expect(!HTMLText.hasVisibleText("<head><style>/* <p> */</style></head><body></body>"))
    }

    @Test func visibleTextAndContent() {
        #expect(!HTMLText.hasVisibleText("<html><head><title>T</title><style>p{}</style></head><body></body></html>"))
        #expect(!HTMLText.hasVisibleText("<div dir=\"ltr\"><br></div>\r\n&nbsp; &nbsp;"))
        #expect(!HTMLText.hasVisibleText("<p style=\"display:none\">preheader</p>"))
        #expect(HTMLText.hasVisibleText("<p style=\"display:none\">preheader</p><p>Shown</p>"))
        #expect(HTMLText.hasVisibleText("<p>&eacute;</p>"))
        #expect(!HTMLText.hasVisibleContent("<html><body><br></body></html>"))
        #expect(HTMLText.hasVisibleContent("<p><IMG src=\"cid:chart@x\"></p>"))
        #expect(HTMLText.hasVisibleContent("<td style=\"background-image:url(cid:bg@x)\"></td>"))
    }
}

@Suite struct PayloadParsingTests {
    private func leaf(_ id: String, _ type: String, _ text: String, charset: String = "UTF-8", extra: [MIMEHeaderField] = [],
                      filename: String? = nil) -> GmailPayloadPart {
        GmailPayloadPart(partID: id, mimeType: type, filename: filename ?? "",
                         headers: [MIMEHeaderField(name: "Content-Type", value: "\(type); charset=\"\(charset)\"")] + extra,
                         size: text.utf8.count, data: Base64URL.encode(Data(text.utf8)), parts: [])
    }

    private let top = [
        MIMEHeaderField(name: "From", value: "\"Ann Example\" <ann@example.com>"),
        MIMEHeaderField(name: "To", value: "me@example.com, Bo <bo@example.com>"),
        MIMEHeaderField(name: "Subject", value: "=?UTF-8?Q?Caf=C3=A9?= plans"),
        MIMEHeaderField(name: "Date", value: "Tue, 1 Jul 2003 10:52:37 +0200"),
        MIMEHeaderField(name: "Message-ID", value: "<m1@example.com>"),
        MIMEHeaderField(name: "References", value: "<r1@example.com> <r2@example.com>"),
        MIMEHeaderField(name: "In-Reply-To", value: "<r2@example.com>"),
        MIMEHeaderField(name: "List-Unsubscribe", value: "<mailto:u@example.com>"),
    ]

    @Test func metadataPayloadGivesHeadersOnly() throws {
        let parsed = try MIMEParser.parse(gmailPayload: GmailPayloadPart(mimeType: "text/plain", headers: top, parts: []))
        #expect(parsed.subject == "Café plans")
        #expect(parsed.from == EmailAddress(name: "Ann Example", email: "ann@example.com"))
        #expect(parsed.to.map(\.email) == ["me@example.com", "bo@example.com"])
        #expect(parsed.date == Date(timeIntervalSince1970: 1_057_049_557))
        #expect(parsed.messageID == "<m1@example.com>" && parsed.inReplyTo == "<r2@example.com>")
        #expect(parsed.references == ["<r1@example.com>", "<r2@example.com>"])
        #expect(parsed.listUnsubscribe == "<mailto:u@example.com>")
        #expect(parsed.htmlBody == nil && parsed.textBody == nil && parsed.attachments.isEmpty)
    }

    @Test func headerOnlyOptionsSkipBodyPartsAndTheirWarnings() throws {
        let flowed = GmailPayloadPart(mimeType: "text/plain",
                                      headers: [.init(name: "Content-Type", value: "text/plain; format=flowed; delsp=yes")],
                                      data: "SGVsbG8", parts: [])
        let html = leaf("1", "text/html", "<p>Hello</p>")
        let alternative = GmailPayloadPart(mimeType: "multipart/alternative", headers: [], parts: [flowed, html])
        let calendar = leaf("2", "text/calendar", "BEGIN:VCALENDAR\r\nEND:VCALENDAR")
        let malformed = GmailPayloadPart(mimeType: "text/plain", headers: [], data: "?!", parts: [])
        let headers = top.filter { $0.name != "Date" } + [.init(name: "Date", value: "invalid date")]
        let root = GmailPayloadPart(mimeType: "multipart/mixed", headers: headers, parts: [alternative, calendar, malformed])
        let full = try MIMEParser.parse(gmailPayload: root)
        #expect(full.textBody == "Hello" && full.htmlBody == "<p>Hello</p>")
        #expect(full.textFormat == .flowed(delSp: true))
        #expect(full.calendarParts.count == 1 && full.attachments.count == 1)
        #expect(full.warnings == ["date: unparseable", "body part is not base64url"])

        let headersOnly = try MIMEParser.parse(gmailPayload: root, options: .init(body: false))
        var expected = full
        expected.htmlBody = nil
        expected.textBody = nil
        expected.textFormat = .fixed
        expected.calendarParts = []
        expected.attachments = []
        expected.warnings = ["date: unparseable"]
        #expect(headersOnly == expected)
    }

    @Test func attachmentOptionsKeepMetadataAndExactSizes() throws {
        let inline = GmailPayloadPart(partID: "1", mimeType: "image/png", filename: "logo.png",
                                      headers: [.init(name: "Content-Disposition", value: "inline"),
                                                .init(name: "Content-ID", value: "<logo@example.com>")],
                                      data: " +/8 \t=ignored", parts: [])
        let sized = GmailPayloadPart(partID: "2", mimeType: "application/pdf", filename: "report.pdf",
                                     headers: [], attachmentID: "ATT", size: 42, data: "eA", parts: [])
        let invalid = GmailPayloadPart(partID: "3", mimeType: "application/pdf", filename: "invalid.pdf",
                                       headers: [], data: "?!", parts: [])
        let forwardedData = Data("Subject: Forwarded\r\n\r\nA note".utf8)
        let forwarded = GmailPayloadPart(partID: "4", mimeType: "message/rfc822", headers: [],
                                         data: Base64URL.encode(forwardedData), parts: [])
        let root = GmailPayloadPart(mimeType: "multipart/mixed", headers: top,
                                    parts: [leaf("0", "text/plain", "Hello"), inline, sized, invalid, forwarded])
        let full = try MIMEParser.parse(gmailPayload: root)
        #expect(full.attachments.map(\.size) == [2, 42, 0, forwardedData.count])
        #expect(full.attachments.map(\.inlineData) == [Data([0xfb, 0xff]), Data("x".utf8), nil, forwardedData])
        #expect(full.attachments.last?.filename == "Forwarded.eml")

        let metadataOnly = try MIMEParser.parse(gmailPayload: root, options: .init(attachmentData: false))
        var expected = full
        for index in expected.attachments.indices {
            expected.attachments[index].inlineData = nil
        }
        #expect(metadataOnly == expected)
    }

    @Test func alternativePrefersHTMLAndKeepsText() throws {
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/alternative", headers: top,
                                    parts: [leaf("0", "text/plain", "Plain"), leaf("1", "text/html", "<p>Rich</p>")])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.htmlBody == "<p>Rich</p>" && parsed.textBody == "Plain")
    }

    @Test func relatedWithInlineImageInsideMixedWithAttachment() throws {
        let image = GmailPayloadPart(partID: "0.1.1", mimeType: "image/png", filename: "logo.png",
                                     headers: [MIMEHeaderField(name: "Content-ID", value: "<logo@x>"),
                                               MIMEHeaderField(name: "Content-Disposition", value: "inline")],
                                     attachmentID: "ATT1", size: 120, parts: [])
        let related = GmailPayloadPart(partID: "0.1", mimeType: "multipart/related", headers: [],
                                       parts: [leaf("0.1.0", "text/html", "<img src=\"cid:logo@x\">"), image])
        let alternative = GmailPayloadPart(partID: "0", mimeType: "multipart/alternative", headers: [],
                                           parts: [leaf("0.0", "text/plain", "See logo"), related])
        let pdf = GmailPayloadPart(partID: "1", mimeType: "application/pdf", filename: "report.pdf",
                                   headers: [MIMEHeaderField(name: "Content-Disposition", value: "attachment; filename=\"report.pdf\"")],
                                   attachmentID: "ATT2", size: 2048, parts: [])
        let footer = leaf("2", "text/plain", "Footer")
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/mixed", headers: top, parts: [alternative, pdf, footer])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.htmlBody?.hasPrefix("<img src=\"cid:logo@x\">") == true)
        #expect(parsed.textBody == "See logo\n\nFooter")
        #expect(parsed.attachments.map(\.filename) == ["logo.png", "report.pdf"])
        #expect(parsed.attachments[0].isInline && parsed.attachments[0].contentID == "logo@x")
        #expect(!parsed.attachments[1].isInline && parsed.attachments[1].gmailAttachmentID == "ATT2")
    }

    @Test func aTextPartAfterAnHTMLBodyKeepsItsLineBreaks() throws {
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/mixed", headers: top,
                                    parts: [leaf("0", "text/html", "<p>Rich</p>"), leaf("1", "text/plain", "List footer\n<unsubscribe>")])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.htmlBody
            == "<p>Rich</p><hr><div style=\"white-space:pre-wrap\">List footer\n&lt;unsubscribe&gt;</div>")
        // The footer alone is not the message's text; readers of the text take it from the joined HTML
        #expect(parsed.textBody == nil && parsed.textFormat == .fixed)
    }

    @Test func textAndHTMLSiblingsInMixedAreAlternatives() throws {
        let text = leaf("0", "text/plain", "Lunch is at noon\nin the atrium.")
        let html = leaf("1", "text/html", "<html><body><p>Lunch is at noon in the atrium.</p></body></html>")
        let pdf = GmailPayloadPart(partID: "2", mimeType: "application/pdf", filename: "menu.pdf",
                                   headers: [.init(name: "Content-Disposition", value: "attachment; filename=\"menu.pdf\"")],
                                   attachmentID: "ATT", size: 10, parts: [])
        for parts in [[text, html], [html, text], [text, html, pdf]] {
            let parsed = try MIMEParser.parse(gmailPayload: GmailPayloadPart(partID: "", mimeType: "multipart/mixed",
                                                                             headers: top, parts: parts))
            #expect(parsed.htmlBody == "<html><body><p>Lunch is at noon in the atrium.</p></body></html>")
            #expect(parsed.textBody == "Lunch is at noon\nin the atrium.")
        }

        let short = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [leaf("0", "text/plain", "Hi"), leaf("1", "text/html", "<p>Hi</p>")]))
        #expect(short.htmlBody == "<p>Hi</p>" && short.textBody == "Hi")

        let blank = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [leaf("0", "text/plain", "The shipment left."), leaf("1", "text/html", "<div dir=\"ltr\"><br></div>")]))
        #expect(blank.htmlBody == nil && blank.textBody == "The shipment left.")
    }

    @Test func differentTextAndHTMLInMixedAreBothShown() throws {
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/mixed", headers: top,
                                    parts: [leaf("0", "text/plain", "List header: weekly digest"),
                                            leaf("1", "text/html", "<p>This week in the project</p>")])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.htmlBody == "<div style=\"white-space:pre-wrap\">List header: weekly digest</div><hr>"
            + "<p>This week in the project</p>")
        #expect(parsed.textBody == nil)
    }

    @Test func textAndHTMLThatOpenAlikeButDivergeAreBothShown() throws {
        let opening = "Weekly status for the Henderson account, prepared by the ops team on Monday morning."
        let text = opening + " Risks: vendor delay on part 7, budget overrun of 4 percent. "
            + "Action: Sam calls the vendor today."
        let html = "<p>" + opening + "</p><p>Highlights: launch went well, churn is down, NPS rose to 61, "
            + "and we signed two new logos.</p>"
        let parsed = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [leaf("0", "text/plain", text), leaf("1", "text/html", html)]))
        #expect(parsed.htmlBody == BodyCollector.htmlBlock(text) + "<hr>" + html)
        #expect(parsed.textBody == nil)
    }

    @Test func htmlSplitAroundAnAttachmentJoinsWithoutARule() throws {
        let pdf = GmailPayloadPart(partID: "1.1", mimeType: "application/pdf", filename: "agenda.pdf",
                                   headers: [.init(name: "Content-Disposition", value: "inline; filename=agenda.pdf")],
                                   attachmentID: "ATT", size: 10, parts: [])
        let split = GmailPayloadPart(partID: "1", mimeType: "multipart/mixed", headers: [],
                                     parts: [leaf("1.0", "text/html", "<div>Here is the agenda.</div>"), pdf,
                                             leaf("1.2", "text/html", "<div>See you Thursday.</div>")])
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/alternative", headers: top,
                                    parts: [leaf("0", "text/plain", "Here is the agenda.\n\nSee you Thursday."), split])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.htmlBody == "<div>Here is the agenda.</div><div>See you Thursday.</div>")
        #expect(parsed.textBody == "Here is the agenda.\n\nSee you Thursday.")
        #expect(parsed.attachments.map(\.filename) == ["agenda.pdf"])
    }

    @Test func ampWatchAndEnrichedAlternativesAreNotAttachments() throws {
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/alternative", headers: top,
                                    parts: [leaf("0", "text/plain", "Plain"),
                                            leaf("1", "text/x-amp-html", "<html amp4email><body>AMP</body></html>"),
                                            leaf("2", "text/watch-html", "<b>Watch</b>"),
                                            leaf("3", "text/enriched", "<bold>Rich</bold>"),
                                            leaf("4", "text/html", "<p>Rich</p>")])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.htmlBody == "<p>Rich</p>" && parsed.textBody == "Plain")
        #expect(parsed.attachments.isEmpty)
    }

    @Test func blankHTMLAlternativeYieldsToText() throws {
        for html in ["<html><body></body></html>", "<div dir=\"ltr\"><br></div>",
                     "<html><body><p style=\"display:none\">Preview only</p>&nbsp;</body></html>"] {
            let root = GmailPayloadPart(partID: "", mimeType: "multipart/alternative", headers: top,
                                        parts: [leaf("0", "text/plain", "Real text"), leaf("1", "text/html", html)])
            let parsed = try MIMEParser.parse(gmailPayload: root)
            #expect(parsed.htmlBody == nil && parsed.textBody == "Real text", "\(html)")
        }
        let image = GmailPayloadPart(partID: "", mimeType: "multipart/alternative", headers: top,
                                     parts: [leaf("0", "text/plain", "[chart]"),
                                             leaf("1", "text/html", "<img src=\"https://example.com/chart.png\">")])
        #expect(try MIMEParser.parse(gmailPayload: image).htmlBody == "<img src=\"https://example.com/chart.png\">")
        let noText = GmailPayloadPart(partID: "", mimeType: "multipart/alternative", headers: top,
                                      parts: [leaf("0", "text/plain", "\n"), leaf("1", "text/html", "<br>")])
        #expect(try MIMEParser.parse(gmailPayload: noText).htmlBody == "<br>")
    }

    @Test func aNamedTextPartIsTheBodyWhenNothingElseIs() throws {
        let single = leaf("", "text/plain", "Notes for the meeting", filename: "body.txt")
        let alone = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: single.mimeType, filename: "body.txt", headers: top + single.headers,
            size: single.size, data: single.data, parts: []))
        #expect(alone.textBody == "Notes for the meeting" && alone.attachments.isEmpty)

        let root = GmailPayloadPart(partID: "", mimeType: "multipart/mixed", headers: top,
                                    parts: [leaf("0", "text/plain", "See the notes."),
                                            leaf("1", "text/plain", "Notes", filename: "notes.txt")])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.textBody == "See the notes.")
        #expect(parsed.attachments.map(\.filename) == ["notes.txt"])

        // Stored by Gmail as an attachment, so there is nothing to show inline
        let stored = GmailPayloadPart(partID: "", mimeType: "text/plain", filename: "log.txt", headers: top,
                                      attachmentID: "ATT", size: 4000, parts: [])
        let storedParsed = try MIMEParser.parse(gmailPayload: stored)
        #expect(storedParsed.textBody == nil && storedParsed.attachments.map(\.filename) == ["log.txt"])
        #expect(!storedParsed.warnings.contains("body part stored as an attachment"))
    }

    @Test func aBodyPartGmailSentAsAnAttachmentIsPendingAndListedAsAFile() throws {
        let html = GmailPayloadPart(partID: "1", mimeType: "text/html",
                                    headers: [MIMEHeaderField(name: "Content-Type", value: "text/html; charset=\"UTF-8\"")],
                                    attachmentID: "ATT-HTML", size: 3_000_000, parts: [])
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/alternative", headers: top,
                                    parts: [leaf("0", "text/plain", "Plain version"), html])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.textBody == "Plain version" && parsed.htmlBody == nil)
        let pending = try #require(parsed.pendingBodyParts.first)
        #expect(parsed.pendingBodyParts.count == 1)
        #expect(pending.partID == "1" && pending.attachmentID == "ATT-HTML" && pending.mimeType == "text/html")
        #expect(pending.size == 3_000_000 && pending.charset?.lowercased() == "utf-8")
        #expect(parsed.attachments.map(\.filename) == ["body.html"])
        let file = try #require(parsed.attachments.first)
        #expect(!file.isInline && file.gmailAttachmentID == "ATT-HTML" && file.mimeType == "text/html")
        #expect(parsed.warnings.contains("body part stored as an attachment"))

        let only = GmailPayloadPart(partID: "", mimeType: "text/plain", headers: top, attachmentID: "ATT-TEXT",
                                    size: 900_000, parts: [])
        let alone = try MIMEParser.parse(gmailPayload: only)
        #expect(alone.textBody == nil && alone.htmlBody == nil)
        #expect(alone.pendingBodyParts.map(\.attachmentID) == ["ATT-TEXT"])
        #expect(alone.attachments.map(\.filename) == ["body.txt"], "a body that cannot be shown can still be opened")

        var filled = html
        filled.data = Base64URL.encode(Data("<p>Rich version</p>".utf8))
        let complete = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/alternative", headers: top,
            parts: [leaf("0", "text/plain", "Plain version"), filled]))
        #expect(complete.htmlBody == "<p>Rich version</p>" && complete.textBody == "Plain version")
        #expect(complete.pendingBodyParts.isEmpty && complete.attachments.isEmpty)
        #expect(!complete.warnings.contains("body part stored as an attachment"))
    }

    @Test func anInvitePartGmailSentAsAnAttachmentIsNotWarnedAsAMissingBody() throws {
        let calendarType = MIMEHeaderField(name: "Content-Type", value: "text/calendar; method=REQUEST")
        let invite = GmailPayloadPart(partID: "1", mimeType: "text/calendar", headers: [calendarType],
                                      attachmentID: "ATT-CAL", size: 2_000, parts: [])
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/mixed", headers: top,
                                    parts: [leaf("0", "text/plain", "Join us"), invite])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.textBody == "Join us")
        #expect(parsed.pendingBodyParts.isEmpty)
        #expect(!parsed.warnings.contains("body part stored as an attachment"))
        #expect(parsed.warnings.contains("other text part sent by attachment ID"))
    }

    @Test func relatedWithoutStartFallsBackToTheFirstPartWithABody() throws {
        let image = GmailPayloadPart(partID: "0", mimeType: "image/png", filename: "logo.png",
                                     headers: [MIMEHeaderField(name: "Content-ID", value: "<logo@x>")],
                                     attachmentID: "ATT1", size: 120, parts: [])
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/related", headers: top,
                                    parts: [image, leaf("1", "text/html", "<p>Logo <img src=\"cid:logo@x\"></p>")])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.htmlBody == "<p>Logo <img src=\"cid:logo@x\"></p>")
        #expect(parsed.attachments.map(\.filename) == ["logo.png"] && parsed.attachments[0].isInline)
    }

    @Test func htmlWithoutAMIMECharsetUsesItsMetaCharset() throws {
        func htmlPart(_ data: Data) -> GmailPayloadPart {
            GmailPayloadPart(partID: "", mimeType: "text/html", headers: top + [.init(name: "Content-Type", value: "text/html")],
                             size: data.count, data: Base64URL.encode(data), parts: [])
        }
        let cyrillic = "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=windows-1251\"></head>"
            + "<body><p>Привет! Отчёт готов.</p></body></html>"
        let parsedCyrillic = try MIMEParser.parse(gmailPayload: htmlPart(try #require(cyrillic.data(using: .windowsCP1251))))
        #expect(parsedCyrillic.htmlBody == cyrillic)

        let japanese = "<html><head><META CHARSET='Shift_JIS'></head><body><p>来週の会議は木曜日です。</p></body></html>"
        let parsedJapanese = try MIMEParser.parse(gmailPayload: htmlPart(try #require(japanese.data(using: .shiftJIS))))
        #expect(parsedJapanese.htmlBody == japanese)

        // Valid UTF-8 is read as UTF-8 whatever the meta says
        let utf8 = "<meta charset=\"iso-8859-1\"><p>café</p>"
        #expect(try MIMEParser.parse(gmailPayload: htmlPart(Data(utf8.utf8))).htmlBody == utf8)

        #expect(BodyCollector.metaCharset(Data("<meta name=\"x\"><meta charset = \"KOI8-R\">".utf8)) == "koi8-r")
        #expect(BodyCollector.metaCharset(Data("<p>charset=koi8-r</p>".utf8)) == nil)
        #expect(BodyCollector.metaCharset(Data("<meta charset=windows-1251>".utf8)) == "windows-1251")
        // UTF-16 labels mean UTF-8 and Western labels are read better by the fallback; neither is used
        for label in ["utf-16", "UTF-16LE", "unicode", "ucs-2", "csunicode", "iso-10646-ucs-2", "unicodeFFFE", "utf-8",
                      "us-ascii", "iso-8859-1", "windows-1252", "iso-8859-15", "x-user-defined",
                      "utf-7", "utf-32", "utf-32le", "ucs-4", "ibm037", "cp037", "ebcdic-us"] {
            #expect(BodyCollector.metaCharset(Data("<meta charset=\"\(label)\">".utf8)) == nil, "\(label)")
        }
    }

    @Test func aUnicodeMetaLabelDoesNotTurnTheBodyIntoUTF16() throws {
        var bytes = Data(("<html><head><meta http-equiv=Content-Type content=\"text/html; charset=unicode\"></head>"
            + "<body><p>Caf").utf8)
        bytes.append(0xE9)
        bytes.append(contentsOf: Array(" opens at 9.</p></body></html>".utf8))
        let part = GmailPayloadPart(partID: "", mimeType: "text/html", headers: top, size: bytes.count,
                                    data: Base64URL.encode(bytes), parts: [])
        let parsed = try MIMEParser.parse(gmailPayload: part)
        #expect(parsed.htmlBody?.contains("<p>Caf\u{E9} opens at 9.</p>") == true)
    }

    @Test func aLatinMetaLabelOnAUTF8BodyKeepsUTF8() throws {
        var bytes = Data(("<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=iso-8859-1\"></head>"
            + "<body><p>We\u{2019}re open \u{2013} see you").utf8)
        bytes.append(0xA0)
        bytes.append(contentsOf: Array(" soon.</p></body></html>".utf8))
        let part = GmailPayloadPart(partID: "", mimeType: "text/html", headers: top, size: bytes.count,
                                    data: Base64URL.encode(bytes), parts: [])
        let html = try #require(try MIMEParser.parse(gmailPayload: part).htmlBody)
        #expect(html.contains("We\u{2019}re open \u{2013} see you"))
        #expect(!html.contains("\u{E2}\u{20AC}"))
    }

    @Test func aDisclaimerPartDoesNotHideTheTextThatQuotesIt() throws {
        let disclaimer = "CONFIDENTIALITY NOTICE: This e-mail and any attachments are intended only for the named "
            + "recipient and may contain privileged information."
        let text = "Approved. Please wire the deposit by Friday and send me the confirmation number.\n\n"
            + "On Mon, Dec 14, 2026, Legal <legal@example.com> wrote:\n> Can you approve the deposit?\n>\n> " + disclaimer
        let html = "<p style=\"font-size:9px\">" + disclaimer + "</p>"
        let parsed = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [leaf("0", "text/plain", text), leaf("1", "text/html", html)]))
        #expect(parsed.htmlBody == BodyCollector.htmlBlock(text) + "<hr>" + html)
        #expect(parsed.textBody == nil)

        // The same start is not enough when the text goes on well past what the HTML shows
        let longer = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [leaf("0", "text/plain", text), leaf("1", "text/html", "<p>Approved. Please wire the deposit.</p>")]))
        #expect(longer.htmlBody?.contains("confirmation number") == true && longer.textBody == nil)
    }

    @Test func htmlWithoutAClosingHeadTagIsShownNextToText() throws {
        let html = "<html><head><title>Q3 report</title><body><h1>Q3 numbers</h1><p>Revenue is up 12%.</p></body></html>"
        let mixed = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [leaf("0", "text/plain", "See the report below."), leaf("1", "text/html", html)]))
        #expect(mixed.htmlBody == BodyCollector.htmlBlock("See the report below.") + "<hr>" + html)

        let alternative = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/alternative", headers: top,
            parts: [leaf("0", "text/plain", "Q3 numbers\nRevenue is up 12%."), leaf("1", "text/html", html)]))
        #expect(alternative.htmlBody == html)
    }

    @Test func aNamedTextPartShownAsTheBodyStaysAnAttachment() throws {
        let notes = leaf("0", "text/plain", "Agenda: budget, hiring",
                         extra: [.init(name: "Content-Disposition", value: "inline; filename=\"notes.txt\"")],
                         filename: "notes.txt")
        let parsed = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [notes, leaf("1", "text/plain", "Notes attached.")]))
        #expect(parsed.textBody == "Agenda: budget, hiring\n\nNotes attached.")
        #expect(parsed.attachments.map(\.filename) == ["notes.txt"])
    }

    @Test func anAlternativeWithOnlyUnshownVersionsStillShowsSomething() throws {
        let enriched = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/alternative", headers: top,
            parts: [leaf("0", "text/enriched", "<bold>Ship</bold> it\r\ntoday.\r\n\r\n<<sigh>\r\n"
                + "<color><param>red</param>Now</color>")]))
        #expect(enriched.textBody == "Ship it today.\n<sigh> Now")
        #expect(enriched.attachments.isEmpty)

        let amp = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/alternative", headers: top,
            parts: [leaf("0", "text/x-amp-html", "<html amp4email><body>Order</body></html>")]))
        #expect(amp.htmlBody == nil && amp.textBody == nil)
        #expect(amp.attachments.map(\.mimeType) == ["text/x-amp-html"])
    }

    @Test func enrichedTextKeepsALoneAngleBracketAsText() throws {
        #expect(BodyCollector.enrichedText("a < b and c > d <bold>x</bold>") == "a < b and c > d x")
        #expect(BodyCollector.enrichedText("<x-color><param>red</param>Hi</x-color>") == "Hi")
        // Many `<` with no `>`: each is text, and the conversion stays linear
        let malformed = String(repeating: "<a", count: 300_000)
        let parsed = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/alternative", headers: top,
            parts: [leaf("0", "text/enriched", malformed)]))
        #expect(parsed.textBody == malformed)
        #expect(parsed.attachments.isEmpty)
    }

    @Test func separateHTMLPartsKeepTheRule() throws {
        let parsed = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [leaf("0", "text/html", "<p>Body</p>"), leaf("1", "text/html", "<p>List footer</p>")]))
        #expect(parsed.htmlBody == "<p>Body</p><hr><p>List footer</p>")

        let attachment = GmailPayloadPart(partID: "1", mimeType: "application/pdf", filename: "a.pdf",
                                          headers: [.init(name: "Content-Disposition", value: "attachment; filename=a.pdf")],
                                          attachmentID: "ATT", size: 10, parts: [])
        let afterAttachment = try MIMEParser.parse(gmailPayload: GmailPayloadPart(
            partID: "", mimeType: "multipart/mixed", headers: top,
            parts: [leaf("0", "text/html", "<p>Body</p>"), attachment, leaf("2", "text/html", "<p>List footer</p>")]))
        #expect(afterAttachment.htmlBody == "<p>Body</p><hr><p>List footer</p>")
    }

    @Test func latin1BodyAndCalendarPart() throws {
        var body = leaf("0", "text/plain", "", charset: "iso-8859-1")
        body.data = Base64URL.encode(Data([0x63, 0x61, 0x66, 0xE9]))
        let ics = leaf("1", "text/calendar", "BEGIN:VCALENDAR\r\nEND:VCALENDAR")
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/mixed", headers: top, parts: [body, ics])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.textBody == "café")
        #expect(parsed.calendarParts.count == 1 && parsed.attachments.first?.filename == "invite.ics")
    }

    @Test func partsLabelledWindows1252ThatHoldUTF8() throws {
        let words = "It\u{2019}s on the \u{201C}agenda\u{201D} \u{2013} see you"
        let html = "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=windows-1252\"></head>"
            + "<body><p>\(words)</p></body></html>"
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/alternative", headers: top,
                                    parts: [leaf("0", "text/plain", words, charset: "Windows-1252"),
                                            leaf("1", "text/html", html, charset: "Windows-1252")])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.textBody == words)
        #expect(parsed.htmlBody == html)
        #expect(parsed.warnings.filter { $0.hasSuffix("used utf-8") }.count == 2, "\(parsed.warnings)")

        var genuine = leaf("0", "text/plain", "", charset: "Windows-1252")
        genuine.data = Base64URL.encode(try #require(words.data(using: .windowsCP1252)))
        let single = try MIMEParser.parse(gmailPayload: GmailPayloadPart(partID: "", mimeType: "multipart/mixed",
                                                                         headers: top, parts: [genuine]))
        #expect(single.textBody == words && !single.warnings.contains { $0.hasPrefix("charset:") })
    }

    @Test func encryptedMessageHasNoBody() throws {
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/encrypted", headers: top,
                                    parts: [leaf("0", "application/pgp-encrypted", "Version: 1")])
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.htmlBody == nil && parsed.textBody == nil && parsed.warnings.contains("encrypted message"))
    }
}
