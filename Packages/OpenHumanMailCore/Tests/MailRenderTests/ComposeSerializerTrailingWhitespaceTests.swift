import Foundation
import Testing
@testable import MailRender

@Suite struct ComposeSerializerTrailingWhitespaceTests {
    private func oldStrip(_ line: String) -> String {
        line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
    }

    @Test func theTrimMatchesTheRegularExpressionItReplaced() {
        let lines = [
            "", " ", "a", "a ", "a  ", "a\t", "a \t \t", " \t", "  lead", "  lead  ", "a b ", "a\u{00A0}", "a\u{2003}",
            "a\u{3000}", "a\u{2028}", "a\u{200B}", "a\u{FEFF}", "a\u{0085}", "a\r", "a\u{0301} ", "caf\u{E9} ", "\u{1F600} ",
            "a\u{200A}\u{2009} ",
        ]
        for line in lines {
            #expect(ComposeSerializer.trimTrailingWhitespace(line) == oldStrip(line), "\(line.unicodeScalars.map(\.value))")
        }
    }

    @Test func plainTextDropsTrailingSpacesAndTabsButKeepsEmptyLines() {
        let doc = RichTextDocument(blocks: [
            .paragraph([.text("one  \t", [])]),
            .paragraph([]),
            .paragraph([.text("  two\u{00A0}", [])]),
        ])
        #expect(ComposeSerializer.plainText(doc, signature: nil) == "one\n\n  two")
    }
}
