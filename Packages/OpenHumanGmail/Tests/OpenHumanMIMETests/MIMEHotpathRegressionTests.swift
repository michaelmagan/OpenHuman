import Foundation
import OpenHumanCore
import Testing
@testable import OpenHumanMIME

@Suite struct MIMEHotpathRegressionTests {
    @Test func foldedHeaderContinuationEnforcesMaxHeaderValueBytes() throws {
        let initial = String(repeating: "a", count: RFC822.maxHeaderValueBytes - 10)
        let continuation = String(repeating: "b", count: 200_000)
        let raw = "Subject: \(initial)\r\n \(continuation)\r\nContent-Type: text/plain\r\n\r\nhello"
        let parsed = try MIMEParser.parse(rfc822: Data(raw.utf8))
        #expect(parsed.subject.utf8.count <= RFC822.maxHeaderValueBytes)
        #expect(parsed.textBody == "hello")
    }

    @Test func largeEmbeddedRFC822ExtractsSubjectAcrossPrefixBoundary() throws {
        let padding = String(repeating: "x", count: 90_000)
        let inner = Data("From: sender@example.com\r\nSubject: Quarterly =?UTF-8?Q?R=C3=A9sum=C3=A9?=\r\n\r\n\(padding)".utf8)
        let encoded = Base64URL.encode(inner)
        #expect(encoded.utf8.count > 87_385)
        let embedded = GmailPayloadPart(partID: "1", mimeType: "message/rfc822", headers: [],
                                        size: inner.count, data: encoded, parts: [])
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/mixed",
                                    headers: [MIMEHeaderField(name: "Subject", value: "Fwd")],
                                    parts: [embedded])
        let parsed = try MIMEParser.parse(gmailPayload: root, options: MIMEParseOptions(body: true, attachmentData: false))
        let attachment = try #require(parsed.attachments.first)
        #expect(attachment.filename == "Quarterly Résumé.eml")
        #expect(attachment.size == inner.count)
    }

    @Test func headerDecoderHandlesManyAdjacentEncodedWordsAndStrictBase64Cases() {
        let words = (0..<300).map { _ in "=?UTF-8?B?w6k=?=" }.joined(separator: " ")
        #expect(HeaderDecoder.decode(words) == String(repeating: "é", count: 300))

        // Base64 words are padded to a multiple of four and decoded by Foundation, which takes surplus padding
        #expect(HeaderDecoder.decode("=?UTF-8?B?QQ?=") == "A")
        #expect(HeaderDecoder.decode("=?UTF-8?B?QQ=?=") == "A")
        #expect(HeaderDecoder.decode("=?UTF-8?B?QQ==?=") == "A")
        #expect(HeaderDecoder.decode("=?UTF-8?B?QUI?=") == "AB")
        #expect(HeaderDecoder.decode("=?UTF-8?B?QUI=?=") == "AB")
        #expect(HeaderDecoder.decode("=?UTF-8?B?Q?=") == "=?UTF-8?B?Q?=")
        #expect(HeaderDecoder.decode("=?UTF-8?B?QUJDRA=?=") == "ABCD")
        #expect(HeaderDecoder.decode("=?UTF-8?B?QQ===?=") == "A")
        #expect(HeaderDecoder.decode("=?UTF-8?B?QQ\t==?=") == "=?UTF-8?B?QQ\t==?=")
        #expect(HeaderDecoder.decode("=?UTF-8?B??=") == "")

        // Q-encoding lowercase/uppercase/invalid hex
        #expect(HeaderDecoder.decode("=?UTF-8?q?caf=c3=a9_ok?=") == "café ok")
        #expect(HeaderDecoder.decode("=?UTF-8?Q?bad=ZZ?=") == "=?UTF-8?Q?bad=ZZ?=")
        #expect(HeaderDecoder.decode("=?UTF-8?Q?cut=2?=") == "=?UTF-8?Q?cut=2?=")
        #expect(HeaderDecoder.decode("=?UTF-8?Q?end=?=") == "=?UTF-8?Q?end=?=")
        // Hex pairs are read as integers, which also take a sign
        #expect(HeaderDecoder.decode("=?UTF-8?Q?a=+9?=") == "a\t")
        #expect(HeaderDecoder.decode("=?UTF-8?Q?a=-0b?=") == "a\0b")

        // A combining mark joins the following "?" into one Character, so no encoded word starts there
        #expect(HeaderDecoder.decode("=?\u{301}UTF-8?Q?x?=") == "=?\u{301}UTF-8?Q?x?=")
        // A combining mark after a space makes it a different Character, so the word still decodes
        #expect(HeaderDecoder.decode("=?UTF-8?Q?a \u{301}?=") == "a \u{301}")
    }

    @Test func mimeDateFastPathMatchesEdgeCasesAndFallbackZones() {
        #expect(MIMEDate.parse("Thu, 01 Jan 1970 00:00:00 +0000") == Date(timeIntervalSince1970: 0))
        #expect(MIMEDate.parse("Wed, 31 Dec 1969 23:59:59 +0000") == Date(timeIntervalSince1970: -1))
        #expect(MIMEDate.parse("Thu, 29 Feb 2024 12:00:00 GMT") != nil)
        #expect(MIMEDate.parse("Wed, 29 Feb 2023 12:00:00 GMT") == nil)
        #expect(MIMEDate.parse("Tue, 29 Feb 2000 00:00:00 +0000") != nil)
        #expect(MIMEDate.parse("Thu, 29 Feb 1900 00:00:00 +0000") == nil)
        #expect(MIMEDate.parse("1 Jul 2003 08:52:37") == Date(timeIntervalSince1970: 1_057_049_557))
        #expect(MIMEDate.parse("1 Jul 2003 08:52") == nil)
        #expect(MIMEDate.parse("1 Jul 2003 08:52 GMT") == Date(timeIntervalSince1970: 1_057_049_520))
        #expect(MIMEDate.parse("1 Jul 2003 03:52:37 EST") == Date(timeIntervalSince1970: 1_057_049_557))
        #expect(MIMEDate.parse("1 Jul 2003 01:52:37 PDT") == Date(timeIntervalSince1970: 1_057_049_557))
        #expect(MIMEDate.parse("Tue, 1 Jul 2003 10:52:37 +0200 (CEST) (extra)") == Date(timeIntervalSince1970: 1_057_049_557))
        #expect(MIMEDate.parse("Tue, 1 Jul 99 08:52:37 GMT") == MIMEDate.parse("Thu, 1 Jul 1999 08:52:37 GMT"))
        #expect(MIMEDate.parse("Sat, 1 Jul 00 08:52:37 GMT") == MIMEDate.parse("Sat, 1 Jul 2000 08:52:37 GMT"))
        #expect(MIMEDate.parse("Thu, 1 Jul 49 08:52:37 GMT") == MIMEDate.parse("Thu, 1 Jul 2049 08:52:37 GMT"))
        #expect(MIMEDate.parse("Sat, 1 Jul 50 08:52:37 GMT") == MIMEDate.parse("Sat, 1 Jul 1950 08:52:37 GMT"))
        // Zone names the formatters do not know stay unparsed
        #expect(MIMEDate.parse("1 Jul 2003 17:52:37 JST") == nil)
        #expect(MIMEDate.parse("1 Jul 2003 08:52:37 +2400") == nil)
        #expect(MIMEDate.parse("1 Jul 2003 8:52:37 GMT") == Date(timeIntervalSince1970: 1_057_049_557))
        #expect(MIMEDate.parse("1 JUL 2003 08:52:37 GMT") == Date(timeIntervalSince1970: 1_057_049_557))
        // US zone names before 1883 are read as local mean time, which the fast path leaves to the formatters
        #expect(MIMEDate.parse("1 Jan 1850 08:52:37 EST") == Date(timeIntervalSince1970: -3_786_775_881))
        #expect(MIMEDate.parse("") == nil)
        #expect(MIMEDate.parse("not a date at all here") == nil)
    }

    @Test func rfc5322DateFormattingMatchesFormatterAcrossEpochBoundaries() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss '+0000'"

        let timestamps: [Double] = [
            -86_400, -1, -0.5, 0, 0.9, 1_057_049_557, 1_709_208_000, 1_791_617_400, 2_524_608_000,
            // Within a millisecond of a whole second the formatter rounds up; before 1582 it is Julian
            0.9996, -0.0004, 1_791_617_400.9996, 28_098_216_732.99994, -14_000_000_000, -62_135_596_800,
        ]
        for ts in timestamps {
            let date = Date(timeIntervalSince1970: ts)
            #expect(MIMEBuilder.rfc5322Date(date) == formatter.string(from: date), "timestamp \(ts)")
        }
    }

    @Test func quotedPrintableAndPercentEncodeMatchEdgeCases() {
        #expect(HeaderEncoding.quotedPrintable("") == "")
        #expect(HeaderEncoding.quotedPrintable("\n") == "\r\n")
        #expect(HeaderEncoding.quotedPrintable("a\r\nb\rc\nd") == "a\r\nb\r\nc\r\nd")
        #expect(HeaderEncoding.quotedPrintable("trail \n\t\n") == "trail=20\r\n=09\r\n")
        #expect(HeaderEncoding.quotedPrintable("a=b café") == "a=3Db caf=C3=A9")

        // Soft wrapping at 75/76 boundary
        let line76 = String(repeating: "a", count: 76)
        #expect(HeaderEncoding.quotedPrintable(line76) == line76)
        let line77 = String(repeating: "a", count: 77)
        #expect(HeaderEncoding.quotedPrintable(line77) == String(repeating: "a", count: 75) + "=\r\naa")

        #expect(HeaderEncoding.percentEncode("a-z_0.9~ é") == "a-z_0.9~%20%C3%A9")
        #expect(ContentType.percentDecode("a%20%C3%A9%ZZ%2") == Data("a é%ZZ%2".utf8))
    }

    @Test func builderChecksBase64AttachmentCollisionsForBase64OnlyBoundary() throws {
        let attachment = OutgoingAttachment(filename: "a.bin", mimeType: "application/octet-stream",
                                            data: Data([1, 2, 3]), isInline: false)
        let msg = OutgoingMessage(
            from: EmailAddress(email: "a@example.com"), to: [EmailAddress(email: "b@example.org")],
            cc: [], bcc: [], replyTo: [], subject: "Test", htmlBody: nil, textBody: "Hi",
            attachments: [attachment], references: [], messageID: "<id@example.com>",
            date: Date(timeIntervalSince1970: 1_791_617_400), extraHeaders: [])
        // "AQID" is the base64 of [1, 2, 3]; builder must reject it and pick the next boundary
        var attempt = 0
        let built = try MIMEBuilder.build(msg, bcc: .strip, boundary: {
            attempt += 1
            return attempt == 1 ? "AQID" : "oh-safe-boundary"
        })
        let text = String(decoding: built, as: UTF8.self)
        #expect(text.contains("boundary=\"oh-safe-boundary\""))
    }

    @Test func flowedTextWrapsLongParagraphLinearlyAndRoundTrips() {
        let long = Array(repeating: "word", count: 2_500).joined(separator: " ")
        let encoded = FlowedText.encode(long)
        let lines = encoded.components(separatedBy: "\n")
        #expect(lines.count > 100)
        #expect(lines.allSatisfy { $0.count <= 78 })
        #expect(FlowedText.decode(encoded, delSp: false) == long)
    }

    @Test func htmlTextExtractCollapseAndTruncatePreserveExactSemantics() {
        #expect(HTMLText.extract("") == "")
        #expect(HTMLText.extract("   \n\n  \t  ") == "")
        #expect(HTMLText.extract("<p>One&nbsp;&nbsp;two</p><script/><div>Three</div>") == "One two\nThree")
        #expect(HTMLText.extract("<p>a\r\nb</p>") == "a\r\nb")
        #expect(HTMLText.extract("<p>a\rb</p>") == "a b")
        #expect(HTMLText.extract("<p>alpha</p><br><br><p>beta</p>") == "alpha\nbeta")
        #expect(HTMLText.extract("ééé", maxBytes: 4) == "éé")
        #expect(HTMLText.extract("ééé", maxBytes: 3) == "é")
        #expect(HTMLText.extract("a👨‍👩‍👧‍👦b", maxBytes: 5) == "a")
        #expect(HTMLText.extract("abc", maxBytes: 0) == "")
    }

    @Test func bodyCollectorCapsWarningsOnHostilePayloads() throws {
        let badParts = (0..<400).map { i in
            GmailPayloadPart(partID: "\(i)", mimeType: "text/plain", headers: [], data: "?!", parts: [])
        }
        let root = GmailPayloadPart(partID: "", mimeType: "multipart/mixed",
                                    headers: [MIMEHeaderField(name: "Subject", value: "Many bad")],
                                    parts: badParts)
        let parsed = try MIMEParser.parse(gmailPayload: root)
        #expect(parsed.warnings.count <= 200)
    }
}
