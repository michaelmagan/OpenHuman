import MailRender
import Testing
import UIKit
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PlainTextLinkTests {
    private let colors = PlainMessageText.Colors(body: .black, quote: .gray, signature: .lightGray, link: .blue)

    private func built(_ lines: [PlainTextLayout.Line]) -> NSAttributedString {
        PlainMessageText.attributed(lines[...], font: .systemFont(ofSize: 16), colors: colors)
    }

    private func links(in text: NSAttributedString) -> [(String, URL)] {
        var found: [(String, URL)] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if let url = value as? URL { found.append(((text.string as NSString).substring(with: range), url)) }
        }
        return found
    }

    @Test func urlsAndMailtoAreLinkedInTheLinkColor() throws {
        let text = built([.init(text: "See https://example.com/a and write to mailto:a@example.com", role: .body)])
        let found = links(in: text)
        #expect(found.map(\.0) == ["https://example.com/a", "mailto:a@example.com"])
        #expect(found.map(\.1.scheme) == ["https", "mailto"])
        let range = (text.string as NSString).range(of: "https://example.com/a")
        #expect(text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor == .blue)
        #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == .black)
    }

    @Test func otherSchemesAreNotLinked() {
        let text = built([.init(text: "javascript:alert(1) file:///etc/passwd ftp://example.com/x", role: .body)])
        #expect(links(in: text).isEmpty)
    }

    @Test func linkRangesFollowTheNewlineJoins() {
        let text = built([
            .init(text: "first https://one.example/a", role: .body),
            .init(text: "> quoted https://two.example/b", role: .quote(depth: 1)),
            .init(text: "-- https://three.example/c", role: .signature),
        ])
        let found = links(in: text)
        #expect(found.map(\.0) == ["https://one.example/a", "https://two.example/b", "https://three.example/c"])
        let quote = (text.string as NSString).range(of: "https://two.example/b")
        #expect(text.attribute(.link, at: quote.location, effectiveRange: nil) as? URL == URL(string: "https://two.example/b"))
        #expect(text.attribute(.foregroundColor, at: quote.location, effectiveRange: nil) as? UIColor == .blue)
        #expect(text.attribute(.link, at: 0, effectiveRange: nil) == nil)
    }
}
