import Foundation
import MailModel
import MailRender
import Testing
import UIKit
@testable import OpenHumanMail

typealias Doc = RichTextDocument

/// A seeded generator, so the random documents are the same on every run.
private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The documents the Mac composer's own tests round-trip through its bridge.
enum PhoneComposeCorpus {
    static let sample = Doc(blocks: [
        .paragraph([.text("Hi ", []), .mention(Mention(name: "Dana", email: "dana@example.com")), .text(",", [])]),
        .paragraph([]),
        .paragraph([.text("Two  spaces, ", []), .text("bold", .bold), .text(" and ", []),
                    .text("both", [.bold, .italic]), .lineBreak, .text("code", .code), .text(" ", []),
                    .link(URL(string: "https://example.com/a?b=1&c=2")!, [.text("a link", .underline)]), .text(" end ", [])]),
        .list(ordered: false, items: [
            [.paragraph([.text("one", [])])],
            [.paragraph([.text("two", .strikethrough)]), .list(ordered: true, items: [[.paragraph([.text("nested", [])])], []])],
            [],
        ]),
        .quote([.paragraph([.text("quoted & <escaped>", [])])]),
        .image(InlineImageRef(contentID: "img-1@example.com", width: 320, height: 200, alt: "Chart")),
        .paragraph([.text(" leading and trailing ", [])]),
    ])

    static let listStart = Doc(blocks: [
        .paragraph([.text("Steps", [])]),
        .list(ordered: true, items: [[.paragraph([.text("third", [])])], [.paragraph([.text("fourth", [])])]], start: 3),
    ])

    static let quoteAroundLists = Doc(blocks: [
        .quote([
            .paragraph([.text("before", [])]),
            .list(ordered: false, items: [[.paragraph([.text("a", [])])], [.paragraph([.text("b", .italic)])]]),
            .paragraph([.text("after", [])]),
        ]),
        .paragraph([.text("reply", [])]),
    ])

    static let textAroundPicture = Doc(blocks: [
        .paragraph([.text("above", [])]),
        .image(InlineImageRef(contentID: "p1@example.com", width: 100, height: 60)),
        .paragraph([.text("below", .bold)]),
    ])

    static var named: [(String, Doc)] {
        [("sample", sample), ("list start", listStart), ("quote around lists", quoteAroundLists),
         ("text around a picture", textAroundPicture)]
    }

    /// 300 documents from one seed: nested lists, quotes, pictures, marks, links, mixed scripts and edge spaces.
    static func random() -> [Doc] {
        var generator = SplitMix64(seed: 0x5E7)
        let words = ["alpha", "beta", "gamma", "δέλτα", "שלום", "日本", "a&b", "<tag>", "x  y", " lead", "trail ", "émoji 🎉"]
        let marks: [Doc.Marks] = [[], .bold, .italic, [.bold, .italic], .underline, .strikethrough, .code]
        func inlines() -> [Doc.Inline] {
            (0..<(1 + Int(generator.next() % 5))).map { _ -> Doc.Inline in
                switch generator.next() % 6 {
                case 0: return .lineBreak
                case 1: return .link(URL(string: "https://e.example/\(generator.next() % 100)")!,
                                     [.text(words[Int(generator.next() % 12)], [])])
                default: return .text(words[Int(generator.next() % UInt64(words.count))],
                                      marks[Int(generator.next() % UInt64(marks.count))])
                }
            }
        }
        func blocks(_ depth: Int) -> [Doc.Block] {
            (0..<(1 + Int(generator.next() % 4))).map { _ -> Doc.Block in
                switch (generator.next() % 5, depth < 2) {
                case (0, true): return .list(ordered: generator.next() % 2 == 0, items: [[.paragraph(inlines())], blocks(depth + 1)])
                case (1, true):
                    // A quote holding nothing but an empty line has no character to carry the quote, so it is not generated
                    let inner = blocks(depth + 1)
                    return Doc(blocks: inner).normalized.blocks.allSatisfy({ $0 == .paragraph([]) }) ? .paragraph(inlines()) : .quote(inner)
                case (2, _): return .image(InlineImageRef(contentID: "c\(generator.next() % 9)@x", width: 10, height: 10))
                default: return .paragraph(inlines())
                }
            }
        }
        // One empty paragraph and no blocks are the same empty text, so the empty document stands for both
        return (0..<300).map { _ in
            let document = Doc(blocks: blocks(0)).normalized
            return document.blocks == [.paragraph([])] ? Doc() : document
        }
    }

    private final class BundleToken {}

    /// The Mac's mail fixtures, bundled into the test target from the package that owns them.
    static func fixtureNames() -> [String] {
        (Bundle(for: BundleToken.self).urls(forResourcesWithExtension: "html", subdirectory: nil) ?? [])
            .map(\.lastPathComponent).sorted()
    }

    static func fixture(_ name: String) -> Doc? {
        guard let url = Bundle(for: BundleToken.self).url(forResource: (name as NSString).deletingPathExtension, withExtension: "html"),
              let html = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return sized(ComposeSerializer.importHTML(html))
    }

    /// A picture without a size shows at a stand-in size and is sent with it, so documents under test carry their sizes.
    static func sized(_ document: Doc) -> Doc {
        document.mappingImages { $0.size == nil ? $0.sized(CGSize(width: 120, height: 80)) : $0 }.normalized
    }
}

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct RichTextRoundTripTests {
    let bridge = AttributedBridge()

    private func roundTrip(_ document: Doc) -> Doc {
        bridge.document(bridge.attributedString(document))
    }

    private func html(_ document: Doc) -> String {
        ComposeSerializer.html(document, signature: nil)
    }

    @Test func theMacCorpusSurvivesTheBridge() {
        for (name, document) in PhoneComposeCorpus.named {
            let back = roundTrip(document)
            #expect(back == document.normalized, "\(name): \(back)")
            #expect(html(back) == html(document), "\(name): html")
        }
    }

    /// Where two serialisations part, with some text each side, so a failing seed can be read at a glance.
    private func firstDifference(_ a: String, _ b: String) -> String {
        let x = Array(a), y = Array(b)
        var n = 0
        while n < min(x.count, y.count), x[n] == y[n] { n += 1 }
        func around(_ s: [Character]) -> String { String(s[max(0, n - 150)..<min(s.count, n + 250)]) }
        return "at \(n): expected ...\(around(x))... but was ...\(around(y))..."
    }

    @Test func randomDocumentsSurviveTheBridge() {
        for (round, document) in PhoneComposeCorpus.random().enumerated() {
            let back = roundTrip(document)
            #expect(back == document, "round \(round): \(firstDifference(html(document), html(back)))")
            #expect(html(back) == html(document), "round \(round): html")
            if back != document { break }
        }
    }

    @Test func everyMailFixtureSurvivesHTMLToDocumentToTextAndBack() {
        let names = PhoneComposeCorpus.fixtureNames()
        #expect(!names.isEmpty, "the fixtures are bundled from Packages/OpenHumanMailCore/Tests/Fixtures/emails")
        var failures: [String] = []
        for name in names {
            guard let document = PhoneComposeCorpus.fixture(name) else {
                failures.append("\(name): unreadable")
                continue
            }
            let back = roundTrip(document)
            if back != document { failures.append("\(name): document") }
            if html(back) != html(document) { failures.append("\(name): html") }
        }
        #expect(failures.isEmpty, "\(failures)")
    }

    @Test func anEmptyDocumentStaysEmpty() {
        #expect(roundTrip(Doc()) == Doc())
        #expect(html(roundTrip(Doc())) == html(Doc()))
    }

    @Test func aPictureKeepsItsSizeAndDescription() {
        let ref = InlineImageRef(contentID: "x@example.com", width: 200, height: 100, alt: "Plan")
        let back = roundTrip(Doc(blocks: [.image(ref)]))
        #expect(back.blocks == [.image(ref)])
    }

    @Test func listNumbersStartWhereTheyWereTold() {
        let text = bridge.attributedString(PhoneComposeCorpus.listStart)
        #expect(text.string.contains("3."))
        #expect(text.string.contains("4."))
    }

    @Test func foreignFormattingIsLeftOutOfTheDocument() {
        let styled = NSMutableAttributedString(string: "red text", attributes: [
            .font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: UIColor.red,
            .backgroundColor: UIColor.yellow,
        ])
        #expect(bridge.document(styled) == Doc(blocks: [.paragraph([.text("red text", .bold)])]))
    }

    @Test func onlyWebAndMailLinksBecomeLinks() {
        let text = NSMutableAttributedString()
        text.append(NSAttributedString(string: "bad", attributes: [.link: URL(string: "javascript:alert(1)")!]))
        text.append(NSAttributedString(string: "good", attributes: [.link: URL(string: "https://example.com")!]))
        let document = bridge.document(text)
        #expect(document == Doc(blocks: [.paragraph([
            .text("bad", []), .link(URL(string: "https://example.com")!, [.text("good", [])]),
        ])]))
    }
}
