import Foundation
import MailModel
import MailTheme
import os
import SwiftSoup
import Testing
@testable import MailRender

@Test(.enabled(if: ProcessInfo.processInfo.environment["OPENHUMAN_PERF"] == "1"))
func oneMegabyteNewsletter() throws {
    let fixture = try #require(EmailFixture.all.first { $0.name == "c01-newsletter-cards" })
    let row = "<tr><td style=\"padding:8px 16px;color:#33415c;font-family:Helvetica,Arial,sans-serif\"><h2 style=\"margin:0\">"
        + "<a href=\"https://news.example/story?id=1&amp;utm_source=mail\" style=\"color:#1d2433\">A headline about the week</a></h2>"
        + "<p class=\"lead\">A paragraph of newsletter text that runs long enough to look like the real thing, with a "
        + "<a href=\"https://news.example/more\">link</a> in it.</p><img src=\"https://img.news.example/p.jpg\" width=\"560\" "
        + "height=\"200\" alt=\"Picture\"></td></tr>"
    var body = ""
    while body.utf8.count < 1_000_000 { body += row }
    let html = fixture.html.replacingOccurrences(of: "<tr><td style=\"padding:24px 32px", with: body + "<tr><td style=\"padding:24px 32px")
    #expect(html.utf8.count > 1_000_000)
    let renderer = MessageRenderer(theme: .dark, appearance: .dark)
    var sanitize: [Duration] = [], render: [Duration] = [], parse: [Duration] = []
    let clock = ContinuousClock()
    for _ in 0..<5 {
        sanitize.append(clock.measure { _ = HTMLSanitizer.sanitize(html) })
        render.append(clock.measure { _ = renderer.render(MessageContent(html: html, text: nil)) })
        parse.append(clock.measure { _ = try? SwiftSoup.parse(html) })
    }
    print("PERF 1 MB newsletter: SwiftSoup parse alone \(parse.sorted()[2]), sanitize \(sanitize.sorted()[2]), "
          + "full render \(render.sorted()[2]) (medians of 5)")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["OPENHUMAN_PERF"] == "1"))
func oneMegabyteTextExtraction() throws {
    let styled = """
        <style>.headline { color: #33415c; background-color: #eee; font-family: Helvetica, sans-serif }</style>
        <div class="row newsletter feature" style="padding:8px 16px;color:#33415c;font-family:Helvetica,Arial,sans-serif">
        <h2 class="headline" style="margin:0"><a href="https://news.example.com/story?id=1&amp;utm_source=mail"
        style="color:#1d2433;text-decoration:underline">A headline about the week</a></h2>
        <p class="lead">A paragraph of newsletter text, with <a href="https://news.example.com/more">a link</a> in it.</p></div>
        """
    let plain = """
        <p>A headline about the week. A paragraph of newsletter text follows with updates to the schedule,
        a summary of the previous meeting, and a list of items for the next discussion.</p>
        """
    let options = SanitizerOptions()
    let sampleCount = 20
    for (name, row) in [("Style-heavy", styled), ("Text-heavy", plain)] {
        let prefix = "<html><body>"
        let suffix = "</body></html>"
        let rowBudget = 1_000_000 - prefix.utf8.count - suffix.utf8.count - "<!---->".utf8.count
        let (rows, padding) = rowBudget.quotientAndRemainder(dividingBy: row.utf8.count)
        let html = prefix + String(repeating: row, count: rows)
            + "<!--" + String(repeating: " ", count: padding) + "-->" + suffix
        #expect(html.utf8.count == 1_000_000)
        let (limited, _) = NestingLimiter.limit(html, maxDepth: options.limits.maxNestingDepth,
                                               maxTableDepth: options.limits.maxTableDepth)
        let content = MessageContent(html: html, text: nil)
        let signposter = OSSignposter(subsystem: "OpenHuman.MailRenderTests", category: name)
        let clock = ContinuousClock()

        func measure(_ name: StaticString, _ operation: () throws -> Void) rethrows -> Duration {
            let interval = signposter.beginInterval(name, id: signposter.makeSignpostID())
            defer { signposter.endInterval(name, interval) }
            return try clock.measure(operation) // flake-ok: opt-in OPENHUMAN_PERF measurement that prints timings and asserts none
        }

        func measureWalk(_ purpose: HTMLSanitizer.Walker.Purpose, interval: StaticString) throws -> Duration {
            let document = try SwiftSoup.parse(limited)
            let body = try #require(document.body())
            var walker = HTMLSanitizer.Walker(options: options, purpose: purpose)
            let duration = withExtendedLifetime(document) { measure(interval) { walker.walk(body) } }
            #expect(!walker.ops.isEmpty)
            return duration
        }

        var parse: [Duration] = [], extract: [Duration] = [], htmlWalk: [Duration] = [], textWalk: [Duration] = []
        for _ in 0..<sampleCount {
            parse.append(try measure("Parse") { _ = try SwiftSoup.parse(limited) })
            var output = ""
            extract.append(measure("Extract") { output = PlainTextExtractor.extract(content) })
            #expect(output.hasPrefix("A headline about the week"))
            htmlWalk.append(try measureWalk(.html, interval: "HTML walk"))
            textWalk.append(try measureWalk(.text, interval: "Text walk"))
        }
        let percentileIndex = (sampleCount * 95 + 99) / 100 - 1
        print("PERF \(name) 1 MB p95 (\(sampleCount) samples): SwiftSoup parse \(parse.sorted()[percentileIndex]), "
              + "full extraction \(extract.sorted()[percentileIndex]), HTML walk \(htmlWalk.sorted()[percentileIndex]), "
              + "text walk \(textWalk.sorted()[percentileIndex])")
    }
}
