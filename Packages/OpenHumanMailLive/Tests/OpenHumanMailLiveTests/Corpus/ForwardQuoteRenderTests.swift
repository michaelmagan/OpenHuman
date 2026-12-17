import Foundation
import MailRender
import OpenHumanCore
import OpenHumanMIME
import Testing

// A forward built by OpenHuman, read back in OpenHuman's own reader
@Suite struct ForwardQuoteRenderTests {
    @Test func aForwardKeepsItsScopedStylesInTheReader() throws {
        let html = """
            <html><head><style>.note{padding-left:7px} td.cell{border-top-width:3px}</style></head>
            <body><p class="note">Styled note</p><table><tr><td class="cell">Cell</td></tr></table></body></html>
            """
        let context = ReplyContext(references: [], subject: "Styles", from: EmailAddress(name: "Ann", email: "ann@example.com"),
                                   to: [EmailAddress(email: "me@example.org")], cc: [], replyTo: [],
                                   date: Date(timeIntervalSince1970: 1_796_000_000), htmlBody: html, gmailThreadID: "")
        let skeleton = ReplyComposer.skeleton(for: context, mode: .forward, myAddresses: ["me@example.org"],
                                              locale: Locale(identifier: "en_US_POSIX"),
                                              timeZone: TimeZone(identifier: "UTC") ?? .current)
        let sanitized = HTMLSanitizer.sanitize(skeleton.quotedHTML)
        let css = sanitized.headCSS.joined(separator: "\n")
        #expect(css.contains("padding-left") && css.contains("border-top-width"), "the forwarded rules survive: \(css)")
        #expect(css.contains("fwd-"), "the rules stay scoped to the forwarded block: \(css)")
        #expect(sanitized.bodyHTML.contains("fwd-"), "the scope class stays on the block: \(sanitized.bodyHTML)")
    }
}
