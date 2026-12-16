import Foundation
import Testing

// The invariants every corpus message is checked against
enum TrickyInvariant: String, CaseIterable, Sendable {
    case parses, bounded, safe, remote, text, search, encoding, inline, stable, headers, markup, reply, forward
}

// Known failures of the current code. Each one is a finding; remove the entry when the code is fixed.
enum TrickyKnownIssue {
    static let latin1 = "iso-8859-1 is decoded as strict Latin-1, so windows-1252 punctuation becomes C1 control characters"
    static let badUTF8 = "a UTF-8 part with one invalid byte is decoded entirely as windows-1252, turning it into mojibake"
    static let forwardFold = "a forward that is not in English, or that comes from Outlook, is hidden behind the quote fold"
    static let mixedSiblings = "text and HTML siblings in multipart/mixed are both shown, so the body appears twice"
    static let emptyHTML = "an empty HTML part hides the text part next to it"
    static let unclosedTags = "unclosed tags make the nesting limiter strip every later tag, including links"
    static let quotedInlineImages = "replies and forwards keep cid: references in the quoted HTML but carry no image parts for them"
    static let missingInlinePart = "an inline image whose part is missing renders as a broken image instead of a placeholder"
    static let longSubject = "a subject with an unbroken run longer than a header line makes the reply impossible to serialize"
    static let quotedActiveContent = "quoted HTML in replies and forwards keeps forms, SVG, data: links and obfuscated script URLs"
}

struct TrickyMail: Sendable, CustomTestStringConvertible {
    let name: String
    // Text a reader sees without expanding anything; it must also be searchable and quoted in replies and forwards
    var snippets: [String] = []
    // Text that may sit behind the quote fold but must be in the rendered message
    var folded: [String] = []
    // Text that must appear exactly once in the visible body
    var once: [String] = []
    var subject: String?
    var subjectContains: String?
    var fromName: String?
    var listID: String?
    var calendar = false
    var attachments: [String] = []
    // Markup the rendered body must keep
    var markup: [String] = []
    var remoteImages = false
    var trackers: [String] = []
    // False when the source bytes are themselves invalid, so a U+FFFD is acceptable
    var validSource = true
    var hasText = true
    var known: [TrickyInvariant: String] = [:]
    var generated: (@Sendable () -> Data)?

    var testDescription: String { name }

    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/tricky-mail")

    func load() throws -> Data {
        if let generated { return generated() }
        return try Data(contentsOf: Self.directory.appendingPathComponent(name + ".eml"))
    }
}

extension TrickyMail {
    private typealias K = TrickyKnownIssue

    static let files: [TrickyMail] = [
        TrickyMail(name: "01-outlook-mso-conditional",
                   snippets: ["Quarterly figures are ready for review.", "Open report"], subject: "Quarterly figures"),
        TrickyMail(name: "02-outlook-latin1-label-cp1252-bytes",
                   snippets: ["The \u{201C}Budget\u{201D} review \u{2013} final draft\u{2026} costs \u{20AC}99."],
                   known: [.text: K.latin1, .search: K.latin1, .encoding: K.latin1, .reply: K.latin1, .forward: K.latin1]),
        TrickyMail(name: "03-outlook-winmail-dat", snippets: ["Please see the attached proposal."],
                   attachments: ["winmail.dat"]),
        TrickyMail(name: "04-apple-mail-split-html", snippets: ["Here is the agenda for Thursday.", "See you Thursday."],
                   attachments: ["agenda.pdf"]),
        TrickyMail(name: "05-gmail-forward-english",
                   snippets: ["FYI, see below.", "The venue contract is signed and the deposit is paid."]),
        TrickyMail(name: "06-gmail-forward-german",
                   snippets: ["Siehe unten.", "Der Vertrag f\u{FC}r den Veranstaltungsort ist unterschrieben."],
                   known: [.text: K.forwardFold]),
        TrickyMail(name: "07-gmail-forward-french",
                   snippets: ["Voir ci-dessous.", "Le contrat de la salle est sign\u{E9}."], known: [.text: K.forwardFold]),
        TrickyMail(name: "08-gmail-forward-japanese",
                   snippets: ["以下をご覧ください。", "会場の契約は署名済みです。"], subject: "Fwd: 会場の契約",
                   known: [.text: K.forwardFold]),
        TrickyMail(name: "09-outlook-forward", snippets: ["Forwarding for visibility.", "The venue contract is signed."],
                   known: [.text: K.forwardFold]),
        TrickyMail(name: "10-mailing-list-plain", snippets: ["The release 2.4 branch is open for fixes until Friday."],
                   subject: "[dev] Release 2.4 branch is open", listID: "Developers <dev.lists.example.org>"),
        TrickyMail(name: "11-mailing-list-footer-part",
                   snippets: ["Meeting notes are posted in the wiki.", "dev mailing list"], listID: "<dev.lists.example.org>"),
        TrickyMail(name: "12-mixed-text-html-siblings", snippets: ["Lunch is at noon in the atrium."],
                   once: ["Lunch is at noon in the atrium."], known: [.text: K.mixedSiblings]),
        TrickyMail(name: "13-empty-html-next-to-text", snippets: ["The shipment left the warehouse this morning."],
                   known: [.text: K.emptyHTML, .reply: K.emptyHTML, .forward: K.emptyHTML]),
        TrickyMail(name: "14-calendar-invite", snippets: ["Design review", "Thursday Dec 3, 2026 10:00 - 11:00 (UTC)"],
                   calendar: true, attachments: ["invite.ics"]),
        TrickyMail(name: "15-dsn-bounce", snippets: ["Delivery to the following recipient failed permanently"],
                   attachments: ["Quarterly plan.eml"]),
        TrickyMail(name: "16-attached-message-nested", snippets: ["Forwarding the original thread as an attachment."],
                   attachments: ["Original thread.eml"]),
        TrickyMail(name: "17-smime-signed", snippets: ["Signed statement: the payment is approved."]),
        TrickyMail(name: "18-text-only", snippets: ["Gr\u{FC}\u{DF}e aus M\u{FC}nchen! Die Pr\u{E4}sentation ist fertig \u{2013} bis morgen."],
                   subject: "Pr\u{E4}sentation"),
        TrickyMail(name: "19-html-only", snippets: ["Welcome aboard", "Your account is ready to use."]),
        TrickyMail(name: "20-cid-inline-image", snippets: ["Here is the chart."], attachments: ["chart.png"],
                   known: [.reply: K.quotedInlineImages, .forward: K.quotedInlineImages]),
        TrickyMail(name: "21-cid-missing", snippets: ["Logo below."], attachments: ["other.png"],
                   known: [.inline: K.missingInlinePart, .reply: K.quotedInlineImages, .forward: K.quotedInlineImages]),
        TrickyMail(name: "22-cid-case-mismatch", snippets: ["Signature logo test."], attachments: ["image001.png"],
                   known: [.reply: K.quotedInlineImages, .forward: K.quotedInlineImages]),
        TrickyMail(name: "23-bad-boundary", snippets: ["The body text survives a wrong boundary."]),
        TrickyMail(name: "24-missing-final-boundary", snippets: ["The closing boundary never arrives."]),
        TrickyMail(name: "25-mixed-line-endings", snippets: ["Mixed line endings still parse."], subject: "Line endings"),
        TrickyMail(name: "26-broken-encoded-words", snippets: ["Header decoding should not break the body."],
                   subjectContains: "Report ready and", fromName: "Jos\u{E9} P\u{E9}rez"),
        TrickyMail(name: "27-invalid-base64", snippets: ["The report is ready."], attachments: ["broken.bin"]),
        TrickyMail(name: "28-raw-utf8-headers", snippets: ["Unencoded header bytes should still read correctly."],
                   subject: "Caf\u{E9} menu \u{2013} na\u{EF}ve r\u{E9}sum\u{E9}", fromName: "Zo\u{EB} Example"),
        TrickyMail(name: "29-raw-cp1252-header", snippets: ["Windows-1252 bytes in a header."],
                   subject: "\u{201C}Quoted\u{201D} subject \u{2013} test", known: [.headers: K.latin1, .encoding: K.latin1]),
        TrickyMail(name: "30-utf8-one-bad-byte",
                   snippets: ["Gr\u{FC}\u{DF}e aus M\u{FC}nchen \u{2013} the quarterly plan is attached."], validSource: false,
                   known: [.text: K.badUTF8, .search: K.badUTF8, .encoding: K.badUTF8, .reply: K.badUTF8, .forward: K.badUTF8]),
        TrickyMail(name: "31-long-lines", snippets: ["Long lines follow."],
                   known: [.reply: K.longSubject, .forward: K.longSubject]),
        TrickyMail(name: "32-rtl-and-emoji",
                   snippets: ["مرحبا بالعالم", "שלום עולם", "\u{1F469}\u{200D}\u{1F4BB}", "The meeting moved to room \u{0663}."],
                   subject: "مرحبا \u{1F44B}"),
        TrickyMail(name: "33-rtl-override", snippets: ["Please review the file named"], subject: "Invoice \u{202E}fdp.exe",
                   attachments: ["invoice\u{202E}fdp.exe"]),
        TrickyMail(name: "34-format-flowed",
                   snippets: ["This paragraph was wrapped by the sender and should be joined back into one line by the reader."],
                   folded: ["A quoted line that was also wrapped by the sender."]),
        TrickyMail(name: "35-format-flowed-delsp", snippets: ["Supercalifragilisticexpialidocious is one word."]),
        TrickyMail(name: "36-xss-kitchen-sink", snippets: ["Hello from the security test.", "Goodbye from the security test."],
                   known: [.reply: K.quotedActiveContent, .forward: K.quotedActiveContent]),
        TrickyMail(name: "37-xss-obfuscated", snippets: ["Obfuscation test start.", "Obfuscation test end."],
                   known: [.reply: K.quotedActiveContent, .forward: K.quotedActiveContent]),
        TrickyMail(name: "38-remote-images-and-trackers", snippets: ["Spring catalog is here.", "Shop now"],
                   remoteImages: true, trackers: ["pixel.example.net", "mailtrack.io"]),
        TrickyMail(name: "39-gmail-reply-quote", snippets: ["Sounds good, see you then."],
                   folded: ["Can we meet Thursday at ten?"]),
        TrickyMail(name: "40-outlook-reply", snippets: ["Approved, thanks."], folded: ["Please approve the budget."]),
        TrickyMail(name: "41-iso-2022-jp", snippets: ["来週の会議は木曜日です。"], subject: "会議の件"),
        TrickyMail(name: "42-koi8-r", snippets: ["Привет! Отчёт готов."]),
        TrickyMail(name: "43-utf8-under-latin1-label", snippets: ["Caf\u{E9} \u{2013} na\u{EF}ve r\u{E9}sum\u{E9}, d\u{E9}j\u{E0} vu."]),
        TrickyMail(name: "44-empty-body", subject: "No body", hasText: false),
        TrickyMail(name: "45-attachment-names", snippets: ["Two attachments with international names."],
                   attachments: ["r\u{E9}sum\u{E9}.pdf", "\u{E9}t\u{E9}.pdf"]),
    ]

    // Bombs and oversized input are built in code so the repository does not carry megabytes of filler
    static let generatedCases: [TrickyMail] = [
        TrickyMail(name: "g1-mime-nesting-bomb", hasText: false, generated: { TrickyMailGenerator.mimeNestingBomb(levels: 200) }),
        TrickyMail(name: "g2-html-nesting-bomb", snippets: ["Deep HTML text."],
                   generated: { TrickyMailGenerator.htmlNestingBomb(depth: 5000) }),
        TrickyMail(name: "g3-thousand-part-bomb", snippets: ["Part bomb body."], attachments: ["part-1.bin", "part-999.bin"],
                   generated: { TrickyMailGenerator.partBomb(parts: 1000) }),
        TrickyMail(name: "g4-huge-single-line", snippets: ["Huge line start."],
                   generated: { TrickyMailGenerator.hugeSingleLine(repeats: 100_000) }),
        TrickyMail(name: "g5-unclosed-tag-flood", snippets: ["Status update.", "full specification"],
                   markup: ["href=\"https://docs.example.com/spec\""], known: [.markup: K.unclosedTags],
                   generated: { TrickyMailGenerator.unclosedTagFlood(spans: 220) }),
    ]

    static let all: [TrickyMail] = files + generatedCases
}

enum TrickyMailGenerator {
    static func header(_ id: String, subject: String, contentType: String) -> String {
        "From: Alice Example <alice@example.com>\r\nTo: Bob Example <bob@example.org>\r\nSubject: \(subject)\r\n"
            + "Date: Tue, 01 Dec 2026 10:00:00 +0000\r\nMessage-ID: <generated-\(id)@example.com>\r\nMIME-Version: 1.0\r\n"
            + "Content-Type: \(contentType)\r\n\r\n"
    }

    static func mimeNestingBomb(levels: Int) -> Data {
        var s = header("mime-bomb", subject: "Nested parts", contentType: "multipart/mixed; boundary=\"n0\"")
        for level in 1..<levels {
            s += "--n\(level - 1)\r\nContent-Type: multipart/mixed; boundary=\"n\(level)\"\r\n\r\n"
        }
        s += "--n\(levels - 1)\r\nContent-Type: text/plain; charset=us-ascii\r\n\r\nDeep MIME text.\r\n"
        for level in stride(from: levels - 1, through: 0, by: -1) { s += "--n\(level)--\r\n" }
        return Data(s.utf8)
    }

    static func htmlNestingBomb(depth: Int) -> Data {
        let html = "<html><body>" + String(repeating: "<div>", count: depth) + "Deep HTML text."
            + String(repeating: "</div>", count: depth) + "</body></html>\r\n"
        return Data((header("html-bomb", subject: "Nested markup", contentType: "text/html; charset=us-ascii") + html).utf8)
    }

    static func partBomb(parts: Int) -> Data {
        var s = header("part-bomb", subject: "Many parts", contentType: "multipart/mixed; boundary=\"pb\"")
        s += "--pb\r\nContent-Type: text/plain; charset=us-ascii\r\n\r\nPart bomb body.\r\n"
        for index in 1..<parts {
            s += "--pb\r\nContent-Type: application/octet-stream; name=\"part-\(index).bin\"\r\n"
                + "Content-Disposition: attachment; filename=\"part-\(index).bin\"\r\nContent-Transfer-Encoding: base64\r\n\r\nAAEC\r\n"
        }
        s += "--pb--\r\n"
        return Data(s.utf8)
    }

    static func hugeSingleLine(repeats: Int) -> Data {
        let line = "Huge line start. " + String(repeating: "abcdefghij", count: repeats) + " Huge line end.\r\n"
        return Data((header("huge-line", subject: "Huge line", contentType: "text/plain; charset=us-ascii") + line).utf8)
    }

    static func unclosedTagFlood(spans: Int) -> Data {
        var html = "<html><body><p>Status update.</p>\r\n"
        for index in 1...spans { html += "<span style=\"color:#333333\">line \(index)<br>\r\n" }
        html += "<p>Read the <a href=\"https://docs.example.com/spec\">full specification</a> now.</p>\r\n</body></html>\r\n"
        return Data((header("unclosed", subject: "Unclosed tags", contentType: "text/html; charset=us-ascii") + html).utf8)
    }
}
