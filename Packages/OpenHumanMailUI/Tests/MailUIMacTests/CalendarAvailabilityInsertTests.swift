import AppKit
import MailFeatures
import MailRender
import Testing
@testable import MailUIMac

@MainActor
@Suite struct CalendarAvailabilityInsertTests {
    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 600), styleMask: [.titled],
                          backing: .buffered, defer: false)
    let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
    let english = Locale(identifier: "en_US")

    init() { window.isReleasedWhenClosed = false }

    func at(_ d: Int, _ h: Int, _ m: Int = 0) -> Date {
        CalendarDateMentions.calendar(losAngeles).date(from: DateComponents(year: 2026, month: 12, day: d, hour: h,
                                                                            minute: m))!
    }

    var times: CalendarAvailability {
        CalendarAvailability(slots: [.init(start: at(1, 9), end: at(1, 9, 30)), .init(start: at(2, 14), end: at(2, 15))],
                             asOf: at(1, 8), ignoresConflicts: false)
    }

    func editor() -> ComposerTextView {
        let text = ComposerTextView.make()
        text.bridge = AttributedBridge(font: .systemFont(ofSize: 14))
        text.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        window.contentView?.addSubview(text)
        text.load(RichTextDocument(blocks: [.paragraph([.text("Hi Sam,", [])]), .paragraph([])]))
        return text
    }

    @Test func theComposerGetsARealBulletedListAsOneEdit() async throws {
        let text = editor()
        let before = text.string
        var doc = try #require(times.document(zones: [losAngeles], locale: english))
        doc.blocks.append(.paragraph([]))
        let end = (text.string as NSString).length
        let placed = try #require(text.replaceText(in: NSRange(location: end, length: 0), with: doc))
        #expect(placed.location == end && NSMaxRange(placed) == (text.string as NSString).length)

        let lines = times.lines(zones: [losAngeles], locale: english)
        let blocks = text.document.blocks
        #expect(blocks.contains(.paragraph([.text("Here are a few times that work for me (PST):", [])])))
        #expect(blocks.contains(.list(ordered: false, items: lines.map { [.paragraph([.text($0, [])])] })),
                "the times are list items, not lines that start with a bullet character")
        let html = ComposeSerializer.html(text.document, signature: nil)
        #expect(html.contains("<ul><li dir=\"auto\">" + lines[0] + "</li><li dir=\"auto\">"))
        let plain = ComposeSerializer.plainText(text.document, signature: nil)
        #expect(plain.contains("\n- " + lines[0] + "\n- " + lines[1]) && !plain.contains("•"))

        await runLoopGoesIdle()
        text.undoManager?.undo()
        #expect(text.string == before, "one undo takes the times out")
    }

    @Test func copyPutsFormattedAndPlainTextOnThePasteboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let text = try #require(times.text(zones: [losAngeles], locale: english))
        let html = try #require(times.html(zones: [losAngeles], locale: english))
        CalendarAvailabilityCopy.write(text: text, html: html, to: board)
        #expect(board.types?.contains(.html) == true && board.types?.contains(.string) == true)
        #expect(board.string(forType: .html) == html && html.contains("<ul><li dir=\"auto\">"))
        #expect(board.string(forType: .string) == text && text.contains("\n- "))
    }
}
