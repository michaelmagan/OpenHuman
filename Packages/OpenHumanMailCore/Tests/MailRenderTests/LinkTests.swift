import Foundation
import OpenHumanLinks
import Testing
@testable import MailRender

@Test func registrableDomains() {
    #expect(RegistrableDomain.of("www.paypal.com") == "paypal.com")
    #expect(RegistrableDomain.of("Mail.Example.CO.UK.") == "example.co.uk")
    #expect(RegistrableDomain.of("a.b.example.com.au") == "example.com.au")
    #expect(RegistrableDomain.of("phish.github.io") == "phish.github.io")
    #expect(RegistrableDomain.of("x.y.blob.core.windows.net") == "y.blob.core.windows.net")
    #expect(RegistrableDomain.of("192.0.2.1") == "192.0.2.1")
    #expect(RegistrableDomain.of("localhost") == "localhost")
    #expect(RegistrableDomain.of("") == nil)
    #expect(RegistrableDomain.of("a..b") == nil)
}

private func check(_ href: String, _ text: String) -> SuspiciousLink? { LinkAnalyzer.check(href: href, displayText: text) }

@Test func mismatchedDisplayDomainsAreFlagged() {
    #expect(check("https://evil.example/x", "https://www.paypal.com/signin")?.reasons == [.domainMismatch])
    #expect(check("https://evil.example/x", "www.paypal.com")?.displayedDestination == "paypal.com")
    #expect(check("https://evil.example/x", "paypal.com")?.actualDestination == "evil.example")
    #expect(check("https://evil.example/x", "<https://paypal.com>.")?.reasons == [.domainMismatch])
    #expect(check("https://evil.example/x", "support@paypal.com")?.reasons == [.domainMismatch])
    #expect(check("mailto:a@evil.example", "help@bank.example")?.reasons == [.addressMismatch])
    #expect(check("mailto:a@evil.example", "www.bank.example")?.reasons == [.domainMismatch])
    #expect(check("https://evil.example", "\u{202E}moc.lapyap.www")?.reasons == [.domainMismatch], "a bidi-override trick is still flagged")
    #expect(check("https://evil.example", "paypal\u{3002}com")?.displayedDestination == "paypal.com")
    #expect(check("https://evil.example", "pay\u{200B}pal.com")?.displayedDestination == "paypal.com")
}

@Test func matchingOrHarmlessLinksAreNotFlagged() {
    #expect(check("https://www.paypal.com/help", "paypal.com") == nil)
    #expect(check("https://news.example.com/x", "https://example.com") == nil, "same registrable domain")
    #expect(check("https://example.com/report.pdf", "report.pdf") == nil, "file names are not domains")
    #expect(check("https://example.com", "Read more") == nil)
    #expect(check("https://example.com", "v1.2.3") == nil)
    #expect(check("mailto:Help@Example.com", "help@example.com") == nil)
    #expect(check("https://example.com", "") == nil)
    #expect(check("https://example.com", "see example.org for details") == nil, "only whole-text destinations count")
}

@Test func dangerousHrefsAreFlaggedWhateverTheText() {
    #expect(check("https://bank.example@evil.example/", "Sign in")?.reasons == [.credentialsInURL])
    #expect(check("http://192.0.2.7/login", "Sign in")?.reasons == [.ipAddressHost])
    #expect(check("http://[2001:db8::1]/", "Sign in")?.reasons == [.ipAddressHost])
    #expect(check("https://xn--pypal-4ve.com/", "Sign in")?.reasons == [.punycodeHost])
    #expect(check("https:\\\\evil.example\\x", "paypal.com")?.actualHost == "evil.example", "backslashes read like WebKit")
}

@Test func navigationURLsMatchTheirHref() throws {
    let link = try #require(check("https://Evil.Example:443?x=1#frag", "paypal.com"))
    #expect(link.matches(URL(string: "https://evil.example/?x=1")!))
    #expect(!link.matches(URL(string: "https://evil.example/other")!))
    let rendered = MessageRenderer().render(.init(html: "<a href=\"https://evil.example/a%20b\">www.bank.example</a>", text: nil))
    guard case .html(let r) = rendered else { Issue.record("expected html"); return }
    #expect(r.suspiciousLink(for: URL(string: "https://evil.example/a%20b")!) != nil)
    #expect(r.suspiciousLink(for: URL(string: "https://bank.example/")!) == nil)
}

@Test func mailtoParsesLikeAComposeLink() throws {
    let prefill = try MailtoLink.parse(string: "mailto:ana@example.com,bo%40example.com?cc=cy@example.com&subject=Hello%20there&body=Line%201%0ALine%202&bcc=hidden@example.com&in-reply-to=%3Cx%40y%3E").get()
    #expect(prefill.to == ["ana@example.com", "bo@example.com"])
    #expect(prefill.cc == ["cy@example.com"])
    #expect(prefill.subject == "Hello there")
    #expect(prefill.body == "Line 1\nLine 2")
    #expect(prefill.droppedBcc)
    #expect(prefill.account == nil)
}

@Test func mailtoAcceptsCommonVariants() throws {
    #expect(try MailtoLink.parse(string: "MAILTO:help@shop.example").get().to == ["help@shop.example"])
    #expect(try MailtoLink.parse(string: "mailto:?to=a@example.com&to=b@example.com").get().to == ["a@example.com", "b@example.com"])
    #expect(try MailtoLink.parse(string: "mailto:Help%20Desk%20%3Chelp@example.com%3E").get().to == ["help@example.com"])
    #expect(try MailtoLink.parse(string: "mailto:a@example.com?subject=a+b").get().subject == "a+b", "+ is literal")
    #expect(try MailtoLink.parse(string: "mailto:?subject=only").get().subject == "only")
}

@Test func mailtoRejectsHostileInput() {
    #expect(MailtoLink.parse(string: "https://example.com") == .failure(.wrongScheme))
    #expect(MailtoLink.parse(string: "mailto:not-an-address") == .failure(.invalidAddress))
    #expect(MailtoLink.parse(string: "mailto:") == .failure(.invalidAddress))
    #expect(MailtoLink.parse(string: "mailto:a@b.example?subject=%ZZ") == .failure(.invalidEncoding))
    let many = (0..<60).map { "u\($0)@example.com" }.joined(separator: ",")
    #expect(MailtoLink.parse(string: "mailto:" + many) == .failure(.tooManyItems))
    #expect(MailtoLink.parse(string: "mailto:a@example.com?body=" + String(repeating: "x", count: 33_000)) == .failure(.tooLong))
    if case .success(let p) = MailtoLink.parse(string: "mailto:a@example.com?subject=a%07b%0Dc") {
        #expect(p.subject == "abc", "control characters are removed")
    } else {
        Issue.record("expected success")
    }
}

@Test func protocolRelativeImagesAreRemoteHTTPS() {
    #expect(URLPolicy.classify("//x.example/a.png", context: .image) == .remote("https://x.example/a.png"))
    #expect(URLPolicy.classify("  //cdn.example/b.gif\n", context: .composeImage) == .remote("https://cdn.example/b.gif"))
    for raw in ["//", "///x.example/a.png", "//\\x.example/a.png", "// x.example/a.png", "//?q=1", "/x.png"] {
        #expect(URLPolicy.classify(raw, context: .image) == .reject, "\(raw)")
    }
    #expect(URLPolicy.classify("//x.example/page", context: .link) == .reject, "links stay explicit")
}

@Test func protocolRelativeImagesFollowTheRemoteImageSetting() {
    let html = "<p>Hi</p><img src=\"//cdn.example/photo.jpg\" width=\"300\" height=\"200\" alt=\"Photo\">"
        + "<div style=\"background:url(//cdn.example/bg.png)\">x</div>"
    let blocked = HTMLSanitizer.sanitize(html, options: SanitizerOptions())
    #expect(!blocked.bodyHTML.contains("cdn.example"))
    #expect(blocked.blockedRemote == 2)
    #expect(blocked.remoteReferences == 2)
    let loaded = HTMLSanitizer.sanitize(html, options: SanitizerOptions(allowRemoteImages: true))
    #expect(loaded.bodyHTML.contains("<img src=\"https://cdn.example/photo.jpg\""))
    #expect(loaded.bodyHTML.contains("https://cdn.example/bg.png"))
    #expect(!loaded.bodyHTML.contains("\"//cdn.example"))
    let tracker = HTMLSanitizer.sanitize("<img src=\"//cdn.example/o.gif\" width=\"1\" height=\"1\">",
                                         options: SanitizerOptions(allowRemoteImages: true))
    #expect(!tracker.bodyHTML.contains("cdn.example"), "pixels are still dropped")
    #expect(tracker.trackers == 1)
}

@Test func telLinksAreKeptAndCheckedLikeOtherLinks() {
    #expect(URLPolicy.classify("tel:+1-555-0100", context: .link) == .allow("tel:+1-555-0100"))
    #expect(URLPolicy.classify("TEL:+1 (555) 0100;ext=12", context: .link) == .allow("tel:+1%20(555)%200100;ext=12"))
    #expect(URLPolicy.classify("tel:+1%20555", context: .link) == .allow("tel:+1%20555"))
    #expect(URLPolicy.classify("tel:%2b1%20555", context: .link) == .allow("tel:%2B1%20555"))
    for raw in ["tel:", "tel:call-me", "tel:+1555/../x", "tel:+1555?x=1", "tel:+1555#x", "tel:+1%2", "tel:<1555>",
                "tel:*%2306%23", "tel:+1555%0A", "tel:*123", "tel:+1555%23", "tel:+1555%2A"] {
        #expect(URLPolicy.classify(raw, context: .link) == .reject, "\(raw)")
    }
    #expect(URLPolicy.classify("tel:+15550100", context: .image) == .reject)
    let s = HTMLSanitizer.sanitize("<a href=\"tel:+1-555-0100\">Call 555.0100</a>")
    #expect(s.bodyHTML.contains("<a href=\"tel:+1-555-0100\" rel=\"noopener noreferrer\">"))
    #expect(check("tel:+1-555-0100", "Call 555.0100") == nil, "a number is not a domain")
}

@Test func telLinkShowingAnotherNumberIsFlagged() {
    let link = check("tel:+1-900-555-0199", "Call PayPal: +1 888 221 1161")
    #expect(link?.reasons == [.phoneMismatch])
    #expect(link?.displayedDestination == "+1 888 221 1161")
    #expect(link?.actualDestination == "+1-900-555-0199")
    let s = HTMLSanitizer.sanitize("<a href=\"tel:+1%20900%205550199\">(888) 221-1161</a>")
    #expect(s.suspiciousLinks.first?.reasons == [.phoneMismatch])
    #expect(s.suspiciousLinks.first?.displayedDestination == "(888) 221-1161")
    #expect(check("tel:+44 20 7946 0958", "020 7946 0958") == nil, "a trunk zero and country code are the same number")
    #expect(check("tel:+1-555-0100;ext=12", "+1 (555) 0100 ext. 12") == nil)
    #expect(check("tel:+1-555-0100", "Call us") == nil)
    #expect(check("tel:911", "Call 555 0100")?.reasons == [.phoneMismatch])
    #expect(check("tel:+1-555-0100", "555 0199 or 555 0100") == nil, "any shown number may match")
}

@Test func telLinksInCommonFormatsAreNotFlagged() {
    #expect(check("tel:+44-20-7123-4567", "+44 (0)20 7123 4567") == nil, "the (0) trunk prefix is not dialled")
    #expect(check("tel:+15550100123,12", "+1 555 010 0123, ext 12") == nil, "a comma starts tones dialled later")
    #expect(check("tel:+15550100123p4567", "+1 555 010 0123, ext 12") == nil, "a p starts tones dialled later")
    #expect(check("tel:+15550100123", "+1 555 010 0123 (24/7)") == nil, "a note in brackets is not part of the number")
    #expect(check("tel:+15550100123", "555-010-0123 / 555-010-0124") == nil, "a spaced slash separates two numbers")
    #expect(check("tel:+15550100123", "Call 2026-12-16 10:00") == nil, "a date is not a number")
    #expect(check("tel:+49301234567", "030/1234567") == nil, "a bare slash still joins a number")
    #expect(check("tel:+1-900-555-0199", "Call PayPal: +1 888 221 1161 (24/7)")?.reasons == [.phoneMismatch])
    #expect(check("tel:+1-900-555-0199,1", "+1 888 221 1161")?.reasons == [.phoneMismatch])
}

@Test func fragmentAndScriptHrefsStayDropped() {
    for raw in ["#section", "javascript:alert(1)", "JaVaScRiPt:alert(1)", "java\tscript:alert(1)", "vbscript:x",
                "data:text/html,hi", "file:///etc/passwd", "tel:javascript:alert(1)"] {
        #expect(URLPolicy.classify(raw, context: .link) == .reject, "\(raw)")
    }
    let s = HTMLSanitizer.sanitize("<a href=\"#top\">Top</a><a href=\"javascript:alert(1)\">x</a>")
    #expect(!s.bodyHTML.contains("href"))
}
