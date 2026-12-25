import Foundation
import OpenHumanCore
import Testing
@testable import OpenHumanMIME

private func addr(_ email: String, _ name: String? = nil) -> EmailAddress { EmailAddress(name: name, email: email) }

private func context(subject: String = "Plan", from: EmailAddress? = addr("alice@example.com", "Alice"),
                     to: [EmailAddress] = [addr("me@example.com"), addr("bob@example.org")],
                     cc: [EmailAddress] = [addr("carol@example.org")], replyTo: [EmailAddress] = [],
                     references: [String] = ["<r1@x>"], inReplyTo: String? = nil, messageID: String? = "<m1@x>",
                     html: String? = nil, text: String? = "line one\n\nline three") -> ReplyContext {
    ReplyContext(messageID: messageID, references: references, inReplyTo: inReplyTo, subject: subject, from: from, to: to,
                 cc: cc, replyTo: replyTo, date: Date(timeIntervalSince1970: 1_791_617_400), htmlBody: html,
                 textBody: text, gmailThreadID: "t1")
}

private func skeleton(_ c: ReplyContext, _ mode: ReplyMode, me: [String] = ["me@example.com"]) -> ReplySkeleton {
    ReplyComposer.skeleton(for: c, mode: mode, myAddresses: me, locale: Locale(identifier: "en_US"),
                           timeZone: TimeZone(identifier: "UTC")!)
}

@Suite struct ReplyComposerTests {
    @Test func replyGoesToSender() {
        let s = skeleton(context(), .reply)
        #expect(s.to == [addr("alice@example.com", "Alice")] && s.cc.isEmpty)
        #expect(s.subject == "Re: Plan" && s.inReplyTo == "<m1@x>" && s.references == ["<r1@x>", "<m1@x>"])
        #expect(s.gmailThreadID == "t1")
    }

    @Test func replyHonoursReplyTo() {
        let s = skeleton(context(replyTo: [addr("list@example.org")]), .reply)
        #expect(s.to == [addr("list@example.org")])
        let all = skeleton(context(replyTo: [addr("list@example.org")]), .replyAll)
        #expect(all.to == [addr("list@example.org")] && all.cc.map(\.email) == ["bob@example.org", "carol@example.org"])
    }

    @Test func replyAllRemovesMeAndDuplicates() {
        let c = context(to: [addr("ME@example.com"), addr("Bob@example.org"), addr("alice@example.com")],
                        cc: [addr("bob@EXAMPLE.org"), addr("dave@example.org"), addr("me@example.com")])
        let s = skeleton(c, .replyAll, me: ["me@Example.com", "alias@example.com"])
        #expect(s.to.map(\.email) == ["alice@example.com"])
        #expect(s.cc.map(\.email) == ["Bob@example.org", "dave@example.org"])
    }

    @Test func replyToOwnMessageGoesToOriginalRecipients() {
        let c = context(from: addr("ME@example.com"), to: [addr("bob@example.org")], cc: [addr("carol@example.org"), addr("me@example.com")])
        let r = skeleton(c, .reply)
        #expect(r.to.map(\.email) == ["bob@example.org"] && r.cc.isEmpty)
        let all = skeleton(c, .replyAll)
        #expect(all.to.map(\.email) == ["bob@example.org"] && all.cc.map(\.email) == ["carol@example.org"])
    }

    @Test func neverBcc() {
        let s = skeleton(context(), .replyAll)
        #expect(Set((s.to + s.cc).map(\.email)).isSubset(of: ["alice@example.com", "bob@example.org", "carol@example.org"]))
    }

    @Test func forward() {
        let s = skeleton(context(subject: "Re: Plan"), .forward)
        #expect(s.to.isEmpty && s.cc.isEmpty && s.subject == "Fwd: Plan")
        #expect(s.inReplyTo == nil && s.references.isEmpty && s.gmailThreadID == nil)
        #expect(s.quotedText.hasPrefix("---------- Forwarded message ---------\nFrom: Alice <alice@example.com>\nDate: "))
        #expect(s.quotedText.contains("\nSubject: Re: Plan\nTo: me@example.com, bob@example.org\nCc: carol@example.org\n\nline one"))
        #expect(s.quotedHTML.contains("data-oh-quote=\"1\"") && s.quotedHTML.contains("Forwarded message"))
        #expect(!s.quotedText.lowercased().contains("bcc"))
    }

    @Test(arguments: [
        ("Hello", "Re: Hello"), ("Re: Hello", "Re: Hello"), ("RE: Hello", "Re: Hello"), ("re:Hello", "Re: Hello"),
        ("Re: Re: Re: Hello", "Re: Hello"), ("Re[2]: Hello", "Re: Hello"), ("Re(3): Hello", "Re: Hello"),
        ("Aw: Hello", "Re: Hello"), ("AW: Hello", "Re: Hello"), ("Sv: Hello", "Re: Hello"), ("WG: Hello", "Re: Hello"),
        ("Fwd: Hello", "Re: Hello"), ("FW: Hello", "Re: Hello"), ("Fw: Re: Hello", "Re: Hello"),
        ("  Re :  Hello  ", "Re: Hello"), ("Re: Aw: Fwd: Hello", "Re: Hello"), ("Re:Re:Re:Re:Re:Re: Hello", "Re: Hello"),
        ("Regarding: Hello", "Re: Regarding: Hello"), ("Reply: Hello", "Re: Reply: Hello"), ("Re: Hello: world", "Re: Hello: world"),
        ("Re[x]: Hello", "Re: Re[x]: Hello"), ("", "Re: "), ("Re:", "Re: "), ("Hello Re: there", "Re: Hello Re: there"),
        ("RE: FW: re: Hello", "Re: Hello"),
    ] as [(String, String)])
    func replySubjects(input: String, expected: String) {
        #expect(skeleton(context(subject: input), .reply).subject == expected)
    }

    @Test func forwardSubject() {
        #expect(skeleton(context(subject: "RE: Fwd: Hello"), .forward).subject == "Fwd: Hello")
        #expect(skeleton(context(subject: "Hello"), .forward).subject == "Fwd: Hello")
    }

    @Test func references() {
        let many = (1...25).map { "<r\($0)@x>" }
        let s = skeleton(context(references: many), .reply)
        #expect(s.references.count == 20 && s.references.first == "<r1@x>" && s.references.last == "<m1@x>")
        #expect(s.references[1] == "<r8@x>")
        let irt = skeleton(context(references: [], inReplyTo: "<p@x>"), .reply)
        #expect(irt.references == ["<p@x>", "<m1@x>"] && irt.inReplyTo == "<m1@x>")
        #expect(skeleton(context(references: []), .reply).references == ["<m1@x>"])
        #expect(skeleton(context(references: [], messageID: nil), .reply).inReplyTo == nil)
    }

    @Test func quoteBlocks() {
        let s = skeleton(context(text: "hello\n\nworld"), .reply)
        #expect(s.quotedText.hasPrefix("On ") && s.quotedText.contains(", Alice <alice@example.com> wrote:\n> hello\n>\n> world"))
        #expect(s.quotedText.contains("2026"))
        #expect(s.quotedHTML.hasPrefix("<div class=\"gmail_quote\" data-oh-quote=\"1\">"))
        #expect(s.quotedHTML.contains("<blockquote class=\"gmail_quote\"") && s.quotedHTML.hasSuffix("</blockquote></div>"))
        #expect(s.quotedHTML.contains("hello<br>"))
        let evil = skeleton(context(from: addr("a@example.com", "<img src=x onerror=alert(1)>")), .reply)
        #expect(!evil.quotedHTML.contains("<img"))
        let htmlOnly = skeleton(context(html: "<p>Hi <b>there</b></p>", text: nil), .reply)
        #expect(htmlOnly.quotedText.contains("> Hi there"))
    }

    @Test func quotedHTMLIsCleaned() {
        let html = """
            <html><head><style>p{}</style><script>alert(1)</script></head><body onload="x()">
            <p onclick="evil()" class="c">Hi <a href="javascript:alert(1)">bad</a> <a href="https://example.com/a?b=1&c=2">ok</a></p>
            <img src="https://tracker.example/pixel.gif" alt="t"><img src="cid:logo@x"><img src="data:image/png;base64,AAAA">
            <!-- comment --><iframe src="https://x"></iframe><SCRIPT>bad()</SCRIPT><div>tail</div></body></html>
            """
        let q = skeleton(context(html: html), .reply).quotedHTML
        for forbidden in ["<script", "alert(1)", "<style", "<head", "onclick", "onload", "tracker.example", "javascript:", "<iframe",
                          "<!--", "<body", "<html", "bad()", "cid:logo@x"] {
            #expect(!q.lowercased().contains(forbidden), "\(forbidden) in \(q)")
        }
        for kept in ["class=\"c\"", "https://example.com/a?b=1&c=2", "<img src=\"data:image/png;base64,AAAA\">", "tail"] {
            #expect(q.contains(kept), "\(kept) missing")
        }
    }

    @Test func replyQuoteLeavesOutHiddenContent() {
        let html = """
            <html><head><style>.pre{display:none !important} .soft{display:none} .mob{display:none}
            @media (max-width:600px){.mob{display:block !important}}</style></head><body>
            <div class="pre" style="display:block">SECRET4</div><div class="soft" style="display:block">Visible soft</div>
            <div class="mob">SECRET5</div><div style="display:none"><div>SECRET1</div>SECRET6</div><p>After hidden</p>
            <span hidden>SECRET2</span><p style="max-height:0;overflow:hidden">SECRET3</p>
            <table><tr><td style="display:none">SECRET7<td>Cell</tr></table><p>Visible end</p></body></html>
            """
        let s = skeleton(context(html: html, text: nil), .reply)
        for secret in (1...7).map({ "SECRET\($0)" }) {
            #expect(!s.quotedHTML.contains(secret), "\(secret) in HTML")
            #expect(!s.quotedText.contains(secret), "\(secret) in text")
        }
        for shown in ["Visible soft", "After hidden", "Cell", "Visible end"] {
            #expect(s.quotedHTML.contains(shown) && s.quotedText.contains(shown), "\(shown) missing")
        }
        #expect(!s.quotedHTML.contains("<style"))
    }

    @Test func replyQuoteTurnsUnloadablePicturesIntoAltText() {
        let html = "<p><img src=\"https://t.example/p.gif\" alt=\"Sale <50%>\"> <img src=\"cid:chart@x\" alt=\"Chart\"></p>"
            + "<div style=\"background-image:url('https://t.example/bg.png');color:red\">x</div>"
        let q = skeleton(context(html: html), .reply).quotedHTML
        #expect(q.contains("Sale &lt;50%&gt;") && q.contains("Chart") && q.contains("style=\"color:red\""))
        #expect(!q.contains("t.example") && !q.contains("cid:") && !q.contains("<img"))
    }

    @Test func forwardKeepsPicturesAndScopesStyles() throws {
        let html = """
            <html><head><style>@import url(https://x.example/y.css); body{background:#eee} p.note{color:red}
            .mob{display:none} /* note */ @media (max-width:600px){.mob{display:block !important}}
            @page{margin:0}</style></head><body><p class="note">Hi</p><div class="mob">Mobile</div>
            <img src="https://cdn.example/logo.png" alt="Logo"><img src="cid:chart@x"></body></html>
            """
        let s = skeleton(context(html: html, text: nil), .forward)
        let q = s.quotedHTML
        #expect(q.contains("<img src=\"https://cdn.example/logo.png\" alt=\"Logo\">") && q.contains("<img src=\"cid:chart@x\">"))
        let marker = try #require(q.range(of: "<div class=\"fwd-"), "the scope class is not one the reader reserves (oh-)")
        let scope = "." + q[q.index(after: q.index(marker.lowerBound, offsetBy: 11))...].prefix { $0 != "\"" }
        let open = try #require(q.range(of: "<style>"))
        let close = try #require(q.range(of: "</style>"))
        let css = q[open.upperBound..<close.lowerBound]
        #expect(css.contains(scope + "{background:#eee}") && css.contains(scope + " p.note{color:red}"))
        #expect(css.contains("@media (max-width:600px){" + scope + " .mob{display:block !important}}"))
        #expect(!css.contains("@import") && !css.contains("@page") && !css.contains("note */"))
        for line in css.split(separator: "\n") {
            #expect(line.hasPrefix(scope) || line.hasPrefix("@media"), "unscoped rule \(line)")
        }
        #expect(q.contains("<div class=\"mob\" style=\"display:none\">Mobile</div>"))
        #expect(s.quotedText.contains("Hi") && !s.quotedText.contains("Mobile") && !s.quotedText.contains("background"))
        #expect(skeleton(context(html: html, text: nil), .forward).quotedHTML == q)
        let plain = skeleton(context(html: "<p>No styles</p>", text: nil), .forward).quotedHTML
        #expect(!plain.contains("fwd-") && plain.contains("<p>No styles</p>"))
    }

    @Test func quotesDropActiveContent() {
        let html = """
            <p>Start</p><a href="java&#x09;script:alert(1)">tab link</a> <a href="&#106;avascript:alert(1)">entity link</a>
            <a href="&#x6A&#x61vascript&colon;alert(1)">named link</a> <a href="data:text/html;base64,PHA+">data link</a>
            <a href="mailto:ann@example.com">mail</a> <a href="https://example.com/ok">web</a> <a href="#top">top</a>
            <img src="jav&#x0A;ascript:alert(1)" alt="bad picture"><img src="data:image/svg+xml;base64,PHN2Zz4=" alt="svg picture">
            <img src="data:image/png;base64,AAAA" alt="png"><table background="vbscript:x"><tr><td>Cell</td></tr></table>
            <svg onload="x()"><svg><text>svg text</text></svg><a xlink:href="https://example.com/svg">svg link</a></svg>
            <math><mtext>math text</mtext></math><form action="https://example.com/post"><input name="pw">
            <button formaction="https://example.com/b">Send it</button><select><option>Option text</option></select>
            <textarea>Typed text</textarea></form>
            <div style="color:red;background:url(&quot;javascript:alert(1)&quot;);width:e\\78pression(1);-moz-binding:url(x)">Styled</div>
            <embed src="x.swf"><p>After embed</p>
            """
        for mode in [ReplyMode.reply, .forward] {
            let q = skeleton(context(html: html, text: nil), mode).quotedHTML
            let lower = q.lowercased()
            for forbidden in ["javascript", "&#106;", "&#x6a", "data:text/html", "data:image/svg", "vbscript", "<svg", "svg text",
                              "<math", "math text", "<form", "<input", "<button", "formaction", "<select", "option text",
                              "<textarea", "<embed", "xlink:href", "e\\78pression", "-moz-binding", "x.swf"] {
                #expect(!lower.contains(forbidden), "\(mode): \(forbidden) in \(q)")
            }
            for kept in ["Start", "tab link", "entity link", "named link", "data link", "href=\"mailto:ann@example.com\"",
                         "href=\"https://example.com/ok\"", "href=\"#top\"", "<img src=\"data:image/png;base64,AAAA\" alt=\"png\">",
                         "Cell", "Send it", "Typed text", "style=\"color:red\"", "Styled", "After embed"] {
                #expect(q.contains(kept), "\(mode): \(kept) missing from \(q)")
            }
        }
    }

    @Test func quotesKeepLinkSchemesRecipientsCanFollow() {
        let targets = [
            "webcal://cal.example.com/team.ics", "ftp://files.example.com/a.zip", "sms:+15550100", "sip:ann@example.com",
            "notes://server/db.nsf", "file://server/share/plan.docx", "ms-word:ofe|u|https://example.com/a.docx",
            "tel:+15550100", "mailto:ann@example.com", "cid:file@x", "https://example.com/ok",
        ]
        let html = targets.enumerated().map { "<a href=\"\($0.element)\">link \($0.offset)</a>" }.joined(separator: " ")
        for mode in [ReplyMode.reply, .forward] {
            let q = skeleton(context(html: html, text: nil), mode).quotedHTML
            for target in targets {
                #expect(q.contains("href=\"" + target + "\""), "\(mode): \(target) missing from \(q)")
            }
        }
    }

    @Test func quotesDropLinkSchemesThatRunCode() {
        let bad = [
            "javascript:alert(1)", "  JaVaScRiPt:alert(1)", "vbscript:msgbox", "VBSCRIPT&colon;msgbox", "livescript:x",
            "live&Tab;script:x", "data:text/html,x", "&#100ata:text/html,x", "data:image/png;base64,AAAA",
            "blob:https://example.com/1", "&#x62;lob:https://example.com/1", "about:blank", "a&#x0D;bout:blank",
        ]
        let html = bad.enumerated().map { "<a href=\"\($0.element)\">link \($0.offset)</a>" }.joined(separator: " ")
        for mode in [ReplyMode.reply, .forward] {
            let q = skeleton(context(html: html, text: nil), mode).quotedHTML
            #expect(!q.contains("href="), "\(mode): \(q)")
            for index in bad.indices {
                #expect(q.contains("link \(index)"), "\(mode): link \(index) text missing from \(q)")
            }
        }
    }

    @Test func aPictureWhoseSourceIsDroppedBecomesItsAltText() {
        var html = "<p>Before</p><img src=\"blob:https://example.com/1\" alt=\"Diagram\" width=\"300\" height=\"200\">"
        html += "<img src=\"jav&#x09;ascript:x\" width=\"1\"><img src=\"data:image/svg+xml;base64,PHN2Zz4=\" alt=\"Vector\">"
        html += "<img src=\"data:image/png;base64,AAAA\" alt=\"png\"><p>After</p>"
        for mode in [ReplyMode.reply, .forward] {
            let q = skeleton(context(html: html, text: nil), mode).quotedHTML
            #expect(q.contains("Diagram") && q.contains("Vector") && q.contains("Before") && q.contains("After"), "\(mode): \(q)")
            #expect(!q.contains("width=") && !q.contains("height=") && !q.contains("<img alt"), "\(mode): \(q)")
            #expect(q.contains("<img src=\"data:image/png;base64,AAAA\" alt=\"png\">"), "\(mode): \(q)")
        }
        let share = "<img src=\"file://server/share/chart.png\" alt=\"Chart\"><img src=\"notes://server/x.png\" alt=\"Note\">"
        let reply = skeleton(context(html: share, text: nil), .reply).quotedHTML
        #expect(reply.contains("Chart") && reply.contains("Note") && !reply.contains("<img"), "a reply loads nothing: \(reply)")
    }

    @Test func quotesDropPicturesOnTheSendersMachineOrNetwork() throws {
        var html = "<html><head><style>.x{background:url(smb://media/y.png);color:blue}</style></head><body>"
        html += #"<p class="x">Styled</p><img src="file:///Users/sam/Desktop/local.png" alt="Local">"#
        html += #"<img src="smb://media/share/b.png" alt="Share"><img src="\\files\share\c.png" alt="Network">"#
        html += #"<img src="C:\pics\d.png" alt="Drive"><img src="afp://media/e.png" alt="Apple share">"#
        html += #"<img src="https://cdn.example/ok.png" alt="Web"><img src="cid:chart@x">"#
        html += #"<img srcset="file:///pics/a.png 1x, https://cdn.example/b.png 2x" src="https://cdn.example/b.png">"#
        html += #"<table background="smb://media/bg.png"><tr><td>Cell</td></tr></table>"#
        html += #"<div style="background:url(file:///pics/bg.png);color:red">Box</div>"#
        html += #"<a href="file://server/share/plan.docx">plan</a></body></html>"#
        for mode in [ReplyMode.reply, .forward] {
            let q = skeleton(context(html: html, text: nil), mode).quotedHTML
            for alt in ["Local", "Share", "Network", "Drive", "Apple share", "Cell", "Box", "Styled"] {
                #expect(q.contains(alt), "\(mode): \(alt) missing from \(q)")
            }
            for source in ["file:///", "smb:", "afp:", #"\\files"#, #"c:\pics"#, #"C:\pics"#, "background=\""] {
                #expect(!q.contains(source), "\(mode): \(source) in \(q)")
            }
            #expect(q.contains("href=\"file://server/share/plan.docx\""), "\(mode): a link is no picture and stays")
        }
        let forward = skeleton(context(html: html, text: nil), .forward).quotedHTML
        #expect(forward.contains("<img src=\"https://cdn.example/ok.png\" alt=\"Web\">"), "\(forward)")
        #expect(forward.contains("<img src=\"cid:chart@x\">") && forward.contains("<img src=\"https://cdn.example/b.png\">"))
        #expect(forward.contains("<table>") && forward.contains("style=\"color:red\""), "\(forward)")
        let open = try #require(forward.range(of: "<style>"))
        let close = try #require(forward.range(of: "</style>"))
        let css = String(forward[open.upperBound..<close.lowerBound])
        #expect(css.contains("color:blue") && !css.contains("url("), "\(css)")
    }

    @Test func forwardedStylesDropDeclarationsThatRunCode() throws {
        let html = """
            <html><head><style>.a{color:red;background:url(javascript:alert(1))} .b{width:expression(alert(1))}
            .c{behavior:url(x.htc)} @font-face{font-family:Mono;src:url(data:font/woff2;base64,AAAA)}
            @font-face{font-family:Bad;src:url(javascript:x)} a[href^="javascript:"]{color:blue}</style></head>
            <body><p class="a">Styled</p></body></html>
            """
        let q = skeleton(context(html: html, text: nil), .forward).quotedHTML
        let open = try #require(q.range(of: "<style>"))
        let close = try #require(q.range(of: "</style>"))
        let css = String(q[open.upperBound..<close.lowerBound])
        #expect(css.contains(" .a{color:red}") && css.contains("font-family:Mono"), "\(css)")
        for forbidden in ["javascript", "expression", "behavior", "Bad", "color:blue"] {
            #expect(!css.contains(forbidden), "\(forbidden) in \(css)")
        }
    }

    @Test func aForwardTurnsACidPictureWithoutAPartIntoItsAltText() {
        var html = "<p>Pictures</p><img src=\"cid:logo@x\" alt=\"Logo\"><img src=\"cid:GONE@x\" alt=\"Gone picture\">"
        html += "<table background=\"cid:gone@x\"><tr><td style=\"color:red;background:url(cid:gone@x)\">Cell</td></tr></table>"
        html += "<a href=\"cid:file@x\">The file</a>"
        var c = context(html: html, text: nil)
        c.inlineContentIDs = ["<logo@x>"]
        let q = skeleton(c, .forward).quotedHTML
        #expect(q.contains("<img src=\"cid:logo@x\" alt=\"Logo\">") && q.contains("Gone picture"))
        #expect(!q.lowercased().contains("cid:gone@x") && q.contains("<td style=\"color:red\">"), "\(q)")
        #expect(q.contains("href=\"cid:file@x\""), "a link loads nothing and stays")
        c.inlineContentIDs = nil
        let unknown = skeleton(c, .forward).quotedHTML
        #expect(unknown.contains("cid:GONE@x") && unknown.contains("cid:logo@x"), "without the parts, every reference stays")
    }

    @Test func scopedSelectorsStayInsideTheBlock() {
        #expect(QuoteStyleSheet.scopeSelector("html body .x", ".s") == ".s .x")
        #expect(QuoteStyleSheet.scopeSelector("body > table", ".s") == ".s table")
        #expect(QuoteStyleSheet.scopeSelector(":root", ".s") == ".s")
        #expect(QuoteStyleSheet.scopeSelector("body.dark p", ".s") == ".s p")
        #expect(QuoteStyleSheet.scopeSelector(".bodytext", ".s") == ".s .bodytext")
        #expect(QuoteStyleSheet.scopeSelector("* + a", ".s") == ".s * + a")
    }

    @Test func replyAllRecognisesMyGmailSpellings() {
        let c = context(to: [addr("bob@example.org")],
                        cc: [addr("firstlast@gmail.com"), addr("First.Last+news@googlemail.com"), addr("first.last@example.com"),
                             addr("me+tag@example.com"), addr("carol@example.org")])
        let s = skeleton(c, .replyAll, me: ["first.last@gmail.com", "me@example.com"])
        #expect(s.cc.map(\.email) == ["bob@example.org", "first.last@example.com", "me+tag@example.com", "carol@example.org"])
        let own = skeleton(context(from: addr("FirstLast@googlemail.com"), to: [addr("bob@example.org")]), .reply,
                           me: ["first.last@gmail.com"])
        #expect(own.to.map(\.email) == ["bob@example.org"])
        #expect(ReplyComposer.mailbox("A.B+x@GoogleMail.com") == "ab@gmail.com")
        #expect(ReplyComposer.mailbox("a.b+x@example.com") == "a.b+x@example.com")
    }

    @Test func hostileHTMLTerminates() {
        let junk = String(repeating: "<a href='", count: 20_000) + String(repeating: "<", count: 20_000)
            + String(repeating: "<script>", count: 5_000) + "<img src=\"http://x" 
        let q = skeleton(context(html: junk), .reply).quotedHTML
        #expect(q.hasPrefix("<div"))
    }

    @Test func messageIDs() {
        let id = ReplyComposer.makeMessageID(from: addr("me@sub.example.com"), uuid: UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789")!)
        #expect(id == "<oh.abcdef01-2345-6789-abcd-ef0123456789@sub.example.com>")
        #expect(ReplyComposer.makeMessageID(from: addr("odd"), uuid: UUID()).hasSuffix("@localhost>"))
    }
}
