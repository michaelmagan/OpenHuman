import AppKit
import MailFeatures
import MailRender
import MailTheme
import Testing
@testable import MailUIMac

@MainActor
@Suite(.serialized)
struct PlainTextDetectionTests {
    static let zone = TimeZone(identifier: "America/New_York")!

    static let reply = """
        Let's meet Tuesday at 3pm to go over it.

        On Mon, Sam wrote:
        > Does Friday at 10am work for you?
        > Thanks
        """

    static func longBody() -> String {
        let filler = String(repeating: "Status line with nothing in it to put on a calendar, only words.\n", count: 620)
        return filler + "Can we talk Tuesday at 3pm about it?"
    }

    static func expectMarked(_ view: PlainTextMessageView, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let storage = view.textView.textStorage else {
            Issue.record("no text storage", sourceLocation: sourceLocation)
            return
        }
        let string = storage.string as NSString
        for (index, span) in view.dateSpans.enumerated() {
            #expect(NSMaxRange(span.range) <= storage.length, "span inside the current text", sourceLocation: sourceLocation)
            guard NSMaxRange(span.range) <= storage.length else { continue }
            #expect(string.substring(with: span.range) == span.words, sourceLocation: sourceLocation)
            let url = storage.attribute(.link, at: span.range.location, effectiveRange: nil) as? URL
            #expect(url?.scheme == PlainTextMessageView.dateScheme, sourceLocation: sourceLocation)
            #expect(url.flatMap(PlainTextMessageView.dateIndex) == index, sourceLocation: sourceLocation)
            #expect(storage.attribute(.underlineStyle, at: span.range.location, effectiveRange: nil) as? Int
                        == NSUnderlineStyle.single.rawValue, sourceLocation: sourceLocation)
        }
        var marks = 0
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length), options: []) { value, _, _ in
            if (value as? URL)?.scheme == PlainTextMessageView.dateScheme { marks += 1 }
        }
        #expect(marks == view.dateSpans.count, "no date links left from an earlier text", sourceLocation: sourceLocation)
    }

    @Test func datesAreFoundOffTheMainThreadAndUnderlined() async throws {
        let body = Self.longBody()
        #expect(body.utf8.count > 39_000)
        let view = PlainTextMessageView(PlainTextDocument.parse(body), theme: .light)
        view.markDates(timeZone: Self.zone)
        #expect(view.dateSpans.isEmpty, "markDates returns before the scan runs")
        try await until { !view.dateSpans.isEmpty }
        let span = try #require(view.dateSpans.first)
        #expect(span.words.contains("Tuesday"))
        let storage = try #require(view.textView.textStorage)
        let url = try #require(storage.attribute(.link, at: span.range.location, effectiveRange: nil) as? URL)
        #expect(url.scheme == PlainTextMessageView.dateScheme)
        #expect(PlainTextMessageView.dateIndex(url) == 0)
        Self.expectMarked(view)
    }

    @Test func datesSurviveTogglingQuotedText() async throws {
        let view = PlainTextMessageView(PlainTextDocument.parse(Self.reply), theme: .light, quotesExpanded: false)
        #expect(view.hasFoldedText)
        view.markDates(timeZone: Self.zone)
        await view.pendingDateScan?.value
        #expect(view.dateSpans.contains { $0.words.contains("Tuesday") })
        #expect(!view.dateSpans.contains { $0.words.contains("Friday") }, "the quote is folded")
        Self.expectMarked(view)

        view.update(quotesExpanded: true, zoom: 1)
        #expect(view.dateSpans.isEmpty, "ranges for the old text are dropped with it")
        await view.pendingDateScan?.value
        #expect(view.dateSpans.contains { $0.words.contains("Tuesday") })
        #expect(view.dateSpans.contains { $0.words.contains("Friday") })
        Self.expectMarked(view)

        view.update(quotesExpanded: false, zoom: 1)
        await view.pendingDateScan?.value
        #expect(view.dateSpans.contains { $0.words.contains("Tuesday") })
        #expect(!view.dateSpans.contains { $0.words.contains("Friday") })
        Self.expectMarked(view)
    }

    @Test func zoomReusesLinksAndKeepsDatesWithoutScanningAgain() async throws {
        let body = """
            Plan at https://example.com/plan for Tuesday at 3pm.

            On Mon, Sam wrote:
            > Old copy at https://example.com/old
            """
        let view = PlainTextMessageView(PlainTextDocument.parse(body), theme: .light, quotesExpanded: false)
        #expect(view.linkScans == 1)
        view.markDates(timeZone: Self.zone)
        await view.pendingDateScan?.value
        let dates = view.dateSpans
        #expect(!dates.isEmpty)
        let scan = view.pendingDateScan

        view.update(quotesExpanded: false, zoom: 1.2)
        #expect(view.linkScans == 1, "zoom keeps the text, so links are not scanned again")
        #expect(view.pendingDateScan == scan, "zoom keeps the text, so dates are not scanned again")
        #expect(view.dateSpans == dates)
        Self.expectMarked(view)
        let storage = try #require(view.textView.textStorage)
        let plan = (storage.string as NSString).range(of: "https://example.com/plan")
        #expect(storage.attribute(.link, at: plan.location, effectiveRange: nil) as? URL == URL(string: "https://example.com/plan"))

        view.update(quotesExpanded: true, zoom: 1.2)
        #expect(view.linkScans == 2)
        let old = (storage.string as NSString).range(of: "https://example.com/old")
        #expect(storage.attribute(.link, at: old.location, effectiveRange: nil) as? URL == URL(string: "https://example.com/old"))
        view.update(quotesExpanded: false, zoom: 1.2)
        #expect(view.linkScans == 2, "each text is scanned for links once")
        view.update(quotesExpanded: true, zoom: 1)
        #expect(view.linkScans == 2)
        await view.pendingDateScan?.value
        Self.expectMarked(view)
    }

    @Test func aStaleDateScanNeverLands() async throws {
        let view = PlainTextMessageView(PlainTextDocument.parse(Self.reply), theme: .light, quotesExpanded: true)
        view.markDates(timeZone: Self.zone)
        let stale = try #require(view.pendingDateScan)
        view.update(quotesExpanded: false, zoom: 1)
        #expect(stale.isCancelled)
        let current = try #require(view.pendingDateScan)
        #expect(current != stale)
        await stale.value
        await current.value
        #expect(view.dateSpans.contains { $0.words.contains("Tuesday") })
        #expect(!view.dateSpans.contains { $0.words.contains("Friday") }, "spans from the expanded text are not applied")
        Self.expectMarked(view)
    }

    @Test func theStaticBuilderStillDetectsLinks() throws {
        let document = PlainTextDocument.parse("See https://example.com/x")
        let out = PlainTextMessageView.attributed(document, theme: .light)
        let at = (out.string as NSString).range(of: "https").location
        #expect(out.attribute(.link, at: at, effectiveRange: nil) as? URL == URL(string: "https://example.com/x"))
        let none = PlainTextMessageView.attributed(document, theme: .light, links: [])
        #expect(none.attribute(.link, at: at, effectiveRange: nil) == nil)
    }
}
