import Foundation
import SwiftSoup
import Testing
@testable import MailRender

private let depthLimit = 60

private func parsedDepth(_ html: String) throws -> Int {
    guard let body = try SwiftSoup.parse(html).body() else { return 0 }
    var deepest = 0
    var pending: [(Element, Int)] = [(body, 0)]
    while let (element, depth) = pending.popLast() {
        deepest = max(deepest, depth)
        for child in element.children() { pending.append((child, depth + 1)) }
    }
    return deepest
}

private func limitedDepth(_ html: String) throws -> Int {
    try parsedDepth(NestingLimiter.limit(html, maxDepth: depthLimit, maxTableDepth: 24).html)
}

@Test func limitedMarkupStaysShallowWhenSwiftSoupParsesIt() throws {
    func r(_ unit: String, _ count: Int = 400) -> String { String(repeating: unit, count: count) }
    let inputs: [String] = [
        (0..<400).map { "<a href=\"https://x.example/\($0)\"><b>x" }.joined(),
        r("<a><em>"), r("<nobr><em>"), r("<font>x<nobr>"),
        r("<main><div></main>"), r("<template><div></template>"), r("<main><span><div></main>"),
        r("<search><div></search>"), "x" + r("<noscript><div></noscript>"), "x" + r("<frameset><div></frameset>"),
        "<table><table></table>" + r("<td>" + r("<span>", 40), 20),
        "<table><table></table><td>" + r(r("<span>", 40) + "</td>", 20),
        r("<div><select></div></select>"), r("<optgroup>"), r("<dd><li></optgroup><td>"), r("<ruby><rt>"),
        r("<b><div>x</b>"), r("<span><div>x</span>"), r("<form><div>x</form>"), r("<h1><p>"),
        (0..<400).map { "<p><font face=f\($0)>x</p>" }.joined(),
        r("<li/>" + r("<span>", 40), 20), r("<div>", 80) + r("<<div>div>"),
        r("<title><td/><div><?<address>"), r("<select><xmp></select><div>"),
        "\u{0}" + r("<noscript><div></noscript>"), "\u{0}" + r("<div><nobr>"),
        r("<div><script><!--<script></script></div></script>"), r("<!-- --!><div>"), r("<![CDATA[</div>]]><div>"),
        "<head><noscript>" + r("<li><ul>", 100) + "</noscript></head><body>" + r(r("<span>", 40) + "<li>", 20),
        r("<span>", 80) + r("<a href=x><object><a href=y>"),
        r("<table><object></table>", 2_000), r("<table><object></table>", 1_000) + r("<i>x", 2_000),
        r("<p><font face=\"Times &amp; Co\">x</p>", 100), r("<p><font face=Arial nowrap>x</p>", 100),
    ]
    for html in inputs {
        #expect(try limitedDepth(html) <= 2 * depthLimit, "\(html.prefix(80))")
    }
}

@Test func randomTagPatternsStayShallowWhenSwiftSoupParsesThem() throws {
    let tags = ["div", "span", "b", "a", "p", "li", "ul", "dd", "td", "tr", "table", "caption", "colgroup", "select",
                "option", "optgroup", "main", "template", "object", "button", "h1", "form", "font", "i", "em", "nobr",
                "ruby", "rt", "section", "noscript", "frameset", "pre", "title", "textarea", "input", "br"]
    let extras = ["x", " ", "<!--", "-->", "</ ", "<", "<td/>", "<li/>", "<div/>", "<b x>", "<?x>"]
    var state: UInt64 = 0x5EED
    func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
    for seed in 0..<300 {
        var unit = ""
        for _ in 0..<(2 + next(4)) {
            switch next(10) {
            case 0, 1: unit += extras[next(extras.count)]
            case 2, 3, 4: unit += "</\(tags[next(tags.count)])>"
            default: unit += "<\(tags[next(tags.count)])>"
            }
        }
        let html = (seed % 3 == 0 ? "" : "x") + String(repeating: unit, count: 250)
        #expect(try limitedDepth(html) <= 2 * depthLimit, "\(unit.debugDescription)")
    }
}

private func links(_ html: String) throws -> [String] {
    try SwiftSoup.parse(html).select("a[href]").array().map { try $0.attr("href") }
}

@Test func markerFloodsAreLimitedCorrectly() throws {
    let markers = String(repeating: "<table><object></table>", count: (4 << 20) / 23)
    let flood = NestingLimiter.limit(markers, maxDepth: 200, maxTableDepth: 24)
    #expect(!flood.changed, "closed tables never nest")
    let half = String(repeating: "<table><object></table>", count: (2 << 20) / 23)
        + String(repeating: "<i>x", count: (2 << 20) / 4)
    let mixed = NestingLimiter.limit(half, maxDepth: 200, maxTableDepth: 24)
    #expect(mixed.changed)
    #expect(try parsedDepth(mixed.html) <= 200)
    #expect(mixed.html.hasPrefix(String(repeating: "<table><object></table>", count: 100)))
}

@Test func linksSurviveManyUnclosedFonts() throws {
    let lines = (0..<40).map { String(format: "<p><font color=\"#%06X\">Line \($0)</p>", $0 * 4_111) }.joined()
    let html = lines + "<p>Read the <a href=\"https://docs.example.com/spec?a=1&amp;b=2\">full specification</a> now.</p>"
    let limited = NestingLimiter.limit(html, maxDepth: 200, maxTableDepth: 24).html
    #expect(try links(limited) == ["https://docs.example.com/spec?a=1&b=2"])
    #expect(try parsedDepth(limited) <= 2 * 200)
}

@Test func fontsWithEntitiesOrBareAttributesKeepTheirStyling() {
    for font in ["<font face=\"Times &amp; Co\">", "<font face=Arial nowrap>", "<font face=\"A&#38;B\">"] {
        let html = String(repeating: "<p>\(font)line</p>", count: 40)
        #expect(NestingLimiter.limit(html, maxDepth: 200, maxTableDepth: 24).html == html, "\(font)")
    }
}
