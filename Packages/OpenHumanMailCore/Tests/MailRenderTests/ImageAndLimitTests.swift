import Foundation
import MailModel
import MailTheme
import OpenHumanCore
import Testing
@testable import MailRender

@Test func trackerHostsMatchSubdomainsOnly() {
    #expect(TrackerList.isTracker(host: "us12.list-manage.com"))
    #expect(TrackerList.isTracker(host: "LIST-MANAGE.COM."))
    #expect(!TrackerList.isTracker(host: "notlist-manage.com"))
    #expect(!TrackerList.isTracker(host: "list-manage.com.evil.example"))
    #expect(TrackerList.isTracker(url: "https://news.example/track/open.php?u=1"))
    #expect(TrackerList.isTracker(url: "https://news.example/WF/OPEN?x"))
    #expect(!TrackerList.isTracker(url: "https://news.example/opening-hours.png"))
}

@Test func contentRuleListIsValidJSON() throws {
    let json = TrackerList.contentRuleListJSON()
    let rules = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
    #expect(rules.count == TrackerList.hosts.count)
    let filters = rules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
    #expect(filters.contains("^https?://(.*\\.)?list-manage\\.com[/:]"))
    for filter in filters {
        #expect(!filter.contains("|") && !filter.contains("[^"), "content-blocker regexes have no disjunction or negated classes")
        let regex = try NSRegularExpression(pattern: filter, options: [.caseInsensitive])
        let host = filter.replacingOccurrences(of: "^https?://(.*\\.)?", with: "").replacingOccurrences(of: "[/:]", with: "")
            .replacingOccurrences(of: "\\.", with: ".")
        for (url, matches) in [("https://\(host)/o.gif", true), ("https://a.\(host)/o.gif", true), ("https://\(host).evil.example/", false)] {
            let found = regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
            #expect(found == matches, "\(filter) on \(url)")
        }
    }
}

@Test func remoteImagesPerSender() {
    let list = ["dana@example.com", "@news.example.org", "@bad", "  @Shop.Example  "]
    #expect(RemoteImageRules.decision(policy: .block, allowedSenders: list, sender: "Dana <DANA@example.com>") == .load)
    #expect(RemoteImageRules.decision(policy: .block, allowedSenders: list, sender: "x@news.example.org") == .load)
    #expect(RemoteImageRules.decision(policy: .block, allowedSenders: list, sender: "x@mail.news.example.org") == .load)
    #expect(RemoteImageRules.decision(policy: .block, allowedSenders: list, sender: "x@shop.example") == .load)
    #expect(RemoteImageRules.decision(policy: .block, allowedSenders: list, sender: "x@evilnews.example.org") == .block)
    #expect(RemoteImageRules.decision(policy: .block, allowedSenders: list, sender: "x@bad") == .block)
    #expect(RemoteImageRules.decision(policy: .ask, allowedSenders: [], sender: "x@y.example") == .block)
    #expect(RemoteImageRules.decision(policy: .ask, allowedSenders: [], sender: "x@y.example", loadOnce: true) == .load)
    #expect(RemoteImageRules.decision(policy: .allow, allowedSenders: [], sender: nil) == .load)
    #expect(RemoteImageRules.decision(policy: .block, allowedSenders: list, sender: nil) == .block)
    #expect(RemoteImageRules.domainEntry(forSender: "Ann <Ann@Mail.Example.com>") == "@mail.example.com")
    #expect(RemoteImageRules.addressEntry(forSender: "Ann <Ann@Mail.Example.com>") == "ann@mail.example.com")
    #expect(RemoteImageRules.domainEntry(forSender: "not an address") == nil)
}

@Test func inlinePartURLs() {
    #expect(InlineParts.contentID(from: URL(string: "ohcid:chart-1@fake.example")!) == "chart-1@fake.example")
    #expect(InlineParts.contentID(fromString: "ohcid:%3Cpart%40x%3E") == "part@x")
    #expect(InlineParts.contentID(fromString: "cid:a%20b") == "a b")
    #expect(InlineParts.contentID(fromString: "https://x.example/a") == nil)
    #expect(InlineParts.contentID(fromString: "ohcid:") == nil)
    #expect(InlineParts.normalize(" <abc@x> ") == "abc@x")
    #expect(InlineParts.matches("<ABC@x>", "abc@x"))
    let url = InlineParts.urlString(forContentID: "<odd id/with?chars@x>")
    #expect(url == "ohcid:odd%20id%2Fwith%3Fchars@x")
    #expect(InlineParts.contentID(fromString: url) == "odd id/with?chars@x")
}

@Test func scopedInlinePartURLsNameTheirMessage() throws {
    let key = MessageKey(account: AccountID(3), rowID: 41, gmailMessageID: GmailMessageID("m41"))
    let scope = InlineParts.scope(for: key)
    #expect(scope == "a3m41")
    let url = InlineParts.urlString(forContentID: "<odd id/with?chars@x>", scope: scope)
    #expect(url == "ohcid:a3m41/odd%20id%2Fwith%3Fchars@x")
    let part = try #require(InlineParts.scopedPart(fromString: url))
    #expect(part.scope == scope && part.contentID == "odd id/with?chars@x")
    #expect(InlineParts.contentID(fromString: url) == "odd id/with?chars@x", "a copied reader URL still names its part")
    #expect(InlineParts.scopedPart(fromString: "ohcid:chart@x") == nil, "an unscoped URL has no scope")
    #expect(InlineParts.scopedPart(fromString: "cid:a3m41/chart@x") == nil, "a cid: URL never carries a scope")
    #expect(InlineParts.scopedPart(fromString: "ohcid:folder/chart@x") == nil, "only the exact scope shape counts")
    #expect(InlineParts.scopedPart(fromString: "ohcid:a3m41/") == nil)
    #expect(InlineParts.unscopedContentID(fromString: "ohcid:a3m41/chart@x") == "a3m41/chart@x")
    #expect(InlineParts.isScope("a1m-5"[...]) && !InlineParts.isScope("a1m"[...]) && !InlineParts.isScope("am1"[...]))
    let html = "<p>x</p><img src=\"ohcid:a1m7/chart@x\"><img src=\"cid:chart@x\">"
    #expect(InlineParts.referencedContentIDs(inHTML: html) == ["chart@x"])
}

@Test func theReaderScopesEveryInlinePictureToItsOwnMessage() {
    let key = MessageKey(account: AccountID(1), rowID: 6, gmailMessageID: GmailMessageID("m6"))
    let html = """
    <html><head><style>.a{background:url("cid:sheet@x")}</style></head><body background="cid:bg@x">\
    <p class="a" style="background-image:url(cid:inline@x)">x</p>\
    <img src="cid:image001.png@01D0"><img src="ohcid:a1m5/stolen@x"><img src="cid:part/one@x">\
    <img src="data:image/png;base64,iVBORw0KGgo="></body></html>
    """
    guard case .html(let rendered) = MessageRenderer().render(MessageContent(html: html, text: nil), for: key,
                                                               context: RenderContext()) else {
        Issue.record("expected html"); return
    }
    #expect(rendered.html.contains("src=\"ohcid:a1m6/image001.png@01D0\""))
    #expect(rendered.html.contains("ohcid:a1m6/bg@x"), "the body background is scoped")
    #expect(rendered.html.contains("ohcid:a1m6/sheet@x"), "a stylesheet picture is scoped")
    #expect(rendered.html.contains("ohcid:a1m6/inline@x"), "an inline style picture is scoped")
    #expect(rendered.html.contains("src=\"ohcid:a1m6/a1m5%2Fstolen@x\""), "an email cannot pick another message's scope")
    #expect(rendered.html.contains("src=\"ohcid:a1m6/part%2Fone@x\""), "a Content-ID holding / stays one ID")
    #expect(!rendered.html.contains("ohcid:a1m5/"))
    #expect(rendered.html.contains("src=\"data:image/png;base64,"), "data: pictures are left alone")
    #expect(rendered.inlineContentIDs.contains("image001.png@01D0"), "the IDs the reader collects stay unscoped")
    #expect(rendered.inlineContentIDs.contains("a1m5/stolen@x"))

    let other = MessageKey(account: AccountID(1), rowID: 7, gmailMessageID: GmailMessageID("m7"))
    guard case .html(let second) = MessageRenderer().render(MessageContent(html: html, text: nil), for: other,
                                                             context: RenderContext()) else {
        Issue.record("expected html"); return
    }
    #expect(second.html.contains("src=\"ohcid:a1m7/image001.png@01D0\""), "the same Content-ID gets another URL")
    guard case .html(let plain) = MessageRenderer().render(MessageContent(html: html, text: nil)) else {
        Issue.record("expected html"); return
    }
    #expect(plain.html.contains("src=\"ohcid:image001.png@01D0\""), "a render for no message keeps the plain form")
}

@Test func nestingLimiterLeavesOrdinaryMailAlone() {
    for fixture in EmailFixture.all {
        let (out, changed) = NestingLimiter.limit(fixture.html, maxDepth: 200, maxTableDepth: 24)
        #expect(!changed && out == fixture.html, "\(fixture.name)")
    }
}

@Test func nestingLimiterCutsDeepAndTableBombs() {
    let deep = String(repeating: "<div>", count: 1_000) + "x" + String(repeating: "</div>", count: 1_000)
    let (limited, changed) = NestingLimiter.limit(deep, maxDepth: 200, maxTableDepth: 24)
    #expect(changed)
    #expect(limited.components(separatedBy: "<div>").count - 1 == 200)
    #expect(limited.components(separatedBy: "</div>").count - 1 == 200)
    let tables = String(repeating: "<table><tr><td>", count: 100) + "x"
    let (cut, _) = NestingLimiter.limit(tables, maxDepth: 200, maxTableDepth: 24)
    #expect(cut.components(separatedBy: "<table>").count - 1 == 24)
    let script = "<script>" + String(repeating: "<div>", count: 500) + "</script><!--" + String(repeating: "<div>", count: 500) + "--><p>x</p>"
    #expect(!NestingLimiter.limit(script, maxDepth: 200, maxTableDepth: 24).changed)
    #expect(!NestingLimiter.limit("<div title=\"a>b\"><p>x</p></div>", maxDepth: 2, maxTableDepth: 1).changed)
}

@Test func impliedClosesDoNotUseUpTheNestingLimit() {
    let report = "<table>" + String(repeating: "<tr><td><font face=Arial>value</td></tr>", count: 250)
        + "</table><a href=\"https://x.example\">Open</a>"
    #expect(!NestingLimiter.limit(report, maxDepth: 200, maxTableDepth: 24).changed)
    #expect(HTMLSanitizer.sanitize(report).bodyHTML.contains("<a href=\"https://x.example\""))

    let cells = "<table><tr>" + String(repeating: "<td><span><b>cell", count: 300) + "</table><p>end</p>"
    #expect(!NestingLimiter.limit(cells, maxDepth: 200, maxTableDepth: 24).changed)
    let items = "<ul>" + String(repeating: "<li><span>item", count: 300) + "</ul><div>after</div>"
    #expect(!NestingLimiter.limit(items, maxDepth: 200, maxTableDepth: 24).changed)
    let paragraphs = String(repeating: "<p><font face=Arial>line</p>", count: 300) + "<div><b>x</b></div>"
    #expect(!NestingLimiter.limit(paragraphs, maxDepth: 200, maxTableDepth: 24).changed)
    let blocks = String(repeating: "<div><span style=\"color:red\">line</div>", count: 300) + "<div>end</div>"
    #expect(!NestingLimiter.limit(blocks, maxDepth: 200, maxTableDepth: 24).changed)
}

@Test func linksSurviveAnInlineTagFlood() {
    let flood = "<p>Status</p>" + String(repeating: "<span style=\"color:#333\">line<br>", count: 220)
        + "<p>Read the <a href=\"https://docs.example/spec\">spec</a> now.</p>"
    let (limited, changed) = NestingLimiter.limit(flood, maxDepth: 200, maxTableDepth: 24)
    #expect(changed, "the spans themselves are still cut")
    #expect(limited.components(separatedBy: "<span").count - 1 == 200)
    #expect(limited.contains("<a href=\"https://docs.example/spec\">spec</a>"))
    #expect(HTMLSanitizer.sanitize(flood).bodyHTML.contains("href=\"https://docs.example/spec\""))

    let links = String(repeating: "<span>", count: 250) + String(repeating: "<a href=\"https://x.example\">x", count: 1_000)
    let (cut, _) = NestingLimiter.limit(links, maxDepth: 200, maxTableDepth: 24)
    #expect(cut.components(separatedBy: "<a ").count - 1 == 1_000, "each link closes the one before it")
    let reopened = (0..<1_000).map { "<a href=\"https://x.example/\($0)\"><li>x" }.joined()
    let (bounded, _) = NestingLimiter.limit(reopened, maxDepth: 200, maxTableDepth: 24)
    #expect(bounded.components(separatedBy: "<a ").count - 1 == 1_000, "each list item closes the link the parser reopened")
}

@Test func misnestedMarkupStillCountsTowardTheLimit() {
    func kept(_ html: String, _ tag: String) -> Int {
        NestingLimiter.limit(html, maxDepth: 200, maxTableDepth: 24).html.components(separatedBy: "<\(tag)").count - 1
    }
    #expect(kept(String(repeating: "<span><div>x</span>", count: 300), "div") <= 200, "an inline end cannot close a block")
    let reopened = (0..<300).map { "<div><font face=\"f\($0)\">x</div>" }.joined()
    #expect(NestingLimiter.limit(reopened, maxDepth: 200, maxTableDepth: 24).changed, "the parser reopens distinct fonts")
    #expect(kept(String(repeating: "<li><blockquote>x", count: 300), "blockquote") <= 200, "a list item stops at a block")
    #expect(kept(String(repeating: "<p><button>x", count: 300), "button") <= 200, "a paragraph stops at a button")
    #expect(kept(String(repeating: "<td><div>x", count: 300), "div") <= 200, "cells outside a table are ignored")
    #expect(kept(String(repeating: "<form><div>x</form>", count: 300), "div") <= 200, "a form end tag closes only the form")
}

@Test func deepMarkupKeepsItsTextAndStaysWithinLimits() throws {
    let html = String(repeating: "<div><span>", count: 3_000) + "deep text" + String(repeating: "</span></div>", count: 3_000)
    guard case .html(let r) = MessageRenderer().render(MessageContent(html: html, text: nil)) else { Issue.record("expected html"); return }
    #expect(r.html.contains("deep text"))
    #expect(r.html.components(separatedBy: "<div>").count < 260)
}

@Test func oversizedMessagesAreCutAndFlagged() {
    let big = "<p>" + String(repeating: "é", count: 3_000_000) + "</p><p>tail</p>"
    let s = HTMLSanitizer.sanitize(big)
    #expect(s.isTruncated)
    #expect(s.bodyHTML.hasPrefix("<p>éé"), "the first 4 MB still render")
    #expect(s.bodyHTML.utf8.count > 3_000_000)
    #expect(!s.bodyHTML.contains("tail"))
    #expect(!s.bodyHTML.contains("\u{FFFD}"), "cut at a character boundary")
    let small = HTMLSanitizer.sanitize("<p>x</p>")
    #expect(!small.isTruncated)
}

@Test func elementLimitTruncates() {
    var limits = RenderLimits()
    limits.maxElements = 50
    let s = HTMLSanitizer.sanitize(String(repeating: "<p>x</p>", count: 200), options: SanitizerOptions(limits: limits))
    #expect(s.isTruncated)
    #expect(s.bodyHTML.components(separatedBy: "<p>").count - 1 == 50)
}

@Test func giantAttributesAreDropped() {
    let s = HTMLSanitizer.sanitize("<p title=\"" + String(repeating: "t", count: 20_000) + "\" class=\""
        + (0..<100).map { "c\($0)" }.joined(separator: " ") + "\">x</p>")
    #expect(!s.bodyHTML.contains("title="))
    #expect(s.bodyHTML.contains("class=\"c0 c1"))
    #expect(!s.bodyHTML.contains("c40"))
}

@Test func giantStylesheetsStopAtTheBudget() {
    let s = HTMLSanitizer.sanitize("<style>.a{color:red}</style><style>" + String(repeating: ".b{color:blue}", count: 50_000) + "</style><p>x</p>")
    #expect(s.headCSS == [".oh-body .a{color:red}"])
}

@Test func cacheKeyCoversEveryInput() {
    let key = MessageKey(account: AccountID(rawValue: 1), rowID: 7, gmailMessageID: GmailMessageID("m7"))
    let light = MessageRenderer(theme: .light, appearance: .light)
    let dark = MessageRenderer(theme: .dark, appearance: .dark)
    let base = light.cacheKey(for: key, context: RenderContext())
    #expect(base == light.cacheKey(for: key, context: RenderContext()))
    #expect(base != dark.cacheKey(for: key, context: RenderContext()))
    #expect(base != light.cacheKey(for: key, context: RenderContext(allowRemoteImages: true)))
    #expect(base != light.cacheKey(for: key, context: RenderContext(colorOverride: .darkColors)))
    #expect(base != light.cacheKey(for: key, context: RenderContext(textFormat: .flowed(delSp: true))))
    var always = light
    always.emailColors = .alwaysOriginal
    #expect(base != always.cacheKey(for: key, context: RenderContext()))
    #expect(base.themeFingerprint == MessageRenderer(theme: .light).themeFingerprint, "stable across instances")
    #expect(!base.stableName.contains("/") && base.stableName.contains("v\(HTMLSanitizer.version)"))
    var limited = light
    limited.options.limits = RenderLimits(maxElements: 10)
    #expect(base != limited.cacheKey(for: key, context: RenderContext()))
    var hosts = light
    hosts.options.trackerHosts = ["tracker.example"]
    #expect(base != hosts.cacheKey(for: key, context: RenderContext()))
    #expect(base.stableName == limited.cacheKey(for: key, context: RenderContext()).stableName, "the name format is unchanged")
    var reader = light
    reader.options.mode = .compose
    reader.options.trimBlankSpace = false
    reader.options.allowRemoteImages = true
    #expect(base == reader.cacheKey(for: key, context: RenderContext()), "options the reader overrides do not split the key")
}

@Test func nestingLimiterPreservesNonASCIIAndEdgeCases() {
    let withinLimit = """
    <!DOCTYPE html><?xml version="1.0"?><!--> <!---> <!-- <div><div></div></div> -->\
    <div title="a>b" data-note='c>d'>café 日本語 🚀👍🏽<br><p>para\
    <SCRIPT><div><div><div></div></div></div></ScRiPt>\
    <STYLE><div><div></div></div></STYLE>\
    <span class="ok">résumé</span></div><unclosed attr="x
    """
    let (fastOut, fastChanged) = NestingLimiter.limit(withinLimit, maxDepth: 10, maxTableDepth: 4)
    #expect(!fastChanged)
    #expect(fastOut == withinLimit)

    let bridged = NSString(string: withinLimit) as String
    let (bridgedOut, bridgedChanged) = NestingLimiter.limit(bridged, maxDepth: 10, maxTableDepth: 4)
    #expect(!bridgedChanged)
    #expect(bridgedOut == withinLimit)

    let deepNonASCII = "<div>café<span>日本語<section>🎉</section></span></div>"
    let (clamped, clampedChanged) = NestingLimiter.limit(deepNonASCII, maxDepth: 2, maxTableDepth: 2)
    #expect(clampedChanged)
    #expect(clamped == "<div>café<span>日本語🎉</span></div>")

    let bridgedClamped = NestingLimiter.limit(NSString(string: deepNonASCII) as String, maxDepth: 2, maxTableDepth: 2)
    #expect(bridgedClamped.changed)
    #expect(bridgedClamped.html == "<div>café<span>日本語🎉</span></div>")

    let tables = "<table><tr><td>α<table><tr><td>β<table><tr><td>γ</td></tr></table></td></tr></table></td></tr></table>"
    let (tableOut, tableChanged) = NestingLimiter.limit(tables, maxDepth: 20, maxTableDepth: 1)
    #expect(tableChanged)
    #expect(tableOut == "<table><tr><td>α<tr><td>β<tr><td>γ</td></tr></td></tr></td></tr></table>")

    let zeroAllTags = NestingLimiter.limit("<div></div>", maxDepth: 0, maxTableDepth: 0)
    #expect(zeroAllTags.changed && zeroAllTags.html.isEmpty)
    let zeroKeepText = NestingLimiter.limit("<DIV>héllo</DIV>", maxDepth: 0, maxTableDepth: 0)
    #expect(zeroKeepText.changed && zeroKeepText.html == "héllo")

    let longTag = String(repeating: "a", count: 40)
    let longDeep = "<\(longTag)><\(longTag)>é</\(longTag)></\(longTag)>"
    let (longOut, longChanged) = NestingLimiter.limit(longDeep, maxDepth: 1, maxTableDepth: 1)
    #expect(longChanged)
    #expect(longOut == "<\(longTag)>é</\(longTag)>")
}

@Test func truncationCutsOnUTF8ScalarBoundaries() {
    #expect(NestingLimiter.truncated("abc", maxBytes: 3) == ("abc", false))
    #expect(NestingLimiter.truncated("abc", maxBytes: 2) == ("ab", true))
    #expect(NestingLimiter.truncated("", maxBytes: 0) == ("", false))
    #expect(NestingLimiter.truncated("x", maxBytes: 0) == ("", true))
    #expect(NestingLimiter.truncated("", maxBytes: -1) == ("", true))

    #expect(NestingLimiter.truncated("é", maxBytes: 1) == ("", true))
    #expect(NestingLimiter.truncated("aé", maxBytes: 2) == ("a", true))
    #expect(NestingLimiter.truncated("aé", maxBytes: 3) == ("aé", false))
    #expect(NestingLimiter.truncated("a中", maxBytes: 2) == ("a", true))
    #expect(NestingLimiter.truncated("a中", maxBytes: 3) == ("a", true))
    #expect(NestingLimiter.truncated("a中", maxBytes: 4) == ("a中", false))
    #expect(NestingLimiter.truncated("a😀", maxBytes: 2) == ("a", true))
    #expect(NestingLimiter.truncated("a😀", maxBytes: 3) == ("a", true))
    #expect(NestingLimiter.truncated("a😀", maxBytes: 4) == ("a", true))
    #expect(NestingLimiter.truncated("a😀", maxBytes: 5) == ("a😀", false))

    let bridged = NSString(string: "a😀b") as String
    let (cut, wasCut) = NestingLimiter.truncated(bridged, maxBytes: 4)
    #expect(wasCut && cut == "a")
}

@Test func sanitizerHiddenFastGateAndEscapingPreserveExactOutput() {
    let html = """
    <div style="padding: 8px !important; color: #33415c">visible café &amp; &lt;résumé&gt;</div>\
    <div style="DISPLAY: none !important">hidden display</div>\
    <div style="visibility: hidden">hidden visibility</div>\
    <div style="overflow: hidden; max-height: 0px">hidden overflow</div>\
    <div style="opacity: 0; font-size: 0">hidden opacity</div>\
    <div style="mso-hide: all; height: 0">hidden mso</div>\
    <div style="mso-hide: all">kept mso</div>\
    <div style="\u{00A0}display: none">hidden nbsp</div>\
    <div style="dis!importantplay: none">hidden important</div>\
    <p title="a&quot;b&#39;c&amp;d&lt;e&gt;f">tail</p>
    """
    let sanitized = HTMLSanitizer.sanitize(html)
    #expect(sanitized.bodyHTML.contains("visible café &amp; &lt;résumé&gt;"))
    #expect(sanitized.bodyHTML.contains("kept mso"))
    #expect(!sanitized.bodyHTML.contains("hidden display"))
    #expect(!sanitized.bodyHTML.contains("hidden visibility"))
    #expect(!sanitized.bodyHTML.contains("hidden overflow"))
    #expect(!sanitized.bodyHTML.contains("hidden opacity"))
    #expect(!sanitized.bodyHTML.contains("hidden mso"))
    #expect(!sanitized.bodyHTML.contains("hidden nbsp"))
    #expect(!sanitized.bodyHTML.contains("hidden important"))
    #expect(sanitized.bodyHTML.contains("title=\"a&quot;b&#39;c&amp;d&lt;e&gt;f\""))
    #expect(escapeText("café & <x>\0") == "café &amp; &lt;x&gt;")
    #expect(escapeAttribute("a\"b'c&d<e>f\0") == "a&quot;b&#39;c&amp;d&lt;e&gt;f")
}

@Test func whitespaceOnlyContentFallsBackOrRendersEmpty() {
    let renderer = MessageRenderer()
    let blank = "  \n\t\r\u{00A0}\u{2003} "
    #expect(renderer.render(MessageContent(html: blank, text: nil)) == .empty)
    #expect(renderer.render(MessageContent(html: blank, text: blank)) == .empty)
    if case .plain(let doc) = renderer.render(MessageContent(html: blank, text: "Hello café")) {
        #expect(doc.blocks == [.body("Hello café")])
    } else {
        Issue.record("expected plain-text fallback when HTML is whitespace only")
    }
    #expect(PlainTextExtractor.extract(MessageContent(html: blank, text: "Plain fallback")) == "Plain fallback")
}
