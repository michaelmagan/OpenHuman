import Foundation
import MailModel
import OpenHumanCore
import Testing
@testable import MailRender

private func sanitized(_ html: String, forward: Bool = false, inlineIDs: Set<String>? = nil) -> SanitizedHTML {
    HTMLSanitizer.sanitize(html, options: SanitizerOptions(isForward: forward, inlineContentIDs: inlineIDs))
}

private let outlookForward = "<div style=\"font-family:Calibri\">Forwarding for visibility.</div>"
    + "<hr style=\"display:inline-block;width:98%\" tabindex=\"-1\">"
    + "<div id=\"divRplyFwdMsg\" dir=\"ltr\"><font face=\"Calibri\"><b>From:</b> Carol Example<br><b>Sent:</b> Monday<br>"
    + "<b>Subject:</b> Venue contract</font><div>&nbsp;</div></div>"
    + "<div><div dir=\"ltr\">The venue contract is signed.</div></div>"

@Test func forwardSubjectsAreRecognized() {
    let forwards = ["FW: Venue", "Fwd: Venue", "fwd:Venue", "WG: Vertrag", "TR : Contrat", "RV: Contrato", "ENC: Contrato",
                    "Doorst: Contract", "PD: Umowa", "I: Contratto", "VB: Avtal", "VL: Sopimus", "[dev] FW: Release",
                    "[a] [b] Fwd: x", "Fwd[2]: x", "FW(3): x", "\u{8F6C}\u{53D1}: \u{5408}\u{540C}", "\u{8F6C}\u{53D1}\u{FF1A}\u{5408}\u{540C}"]
    for subject in forwards { #expect(ForwardSubject.isForward(subject), "\(subject)") }
    let others = ["RE: FW: Venue", "Re: Fwd: Venue", "AW: WG: Vertrag", "VS: Sopimus", "Venue contract", "", "Fwd",
                  "Forward planning: Q3", "Information: x", "[dev] Release: 2.4"]
    for subject in others { #expect(!ForwardSubject.isForward(subject), "\(subject)") }
}

@Test func forwardSubjectsBehindGatewayTagsAreRecognized() {
    let forwards = ["EXTERNAL: FW: Venue", "External: Fwd: Venue", "EXT: FW: Venue", "Extern: WG: Vertrag",
                    "CAUTION: FW: Invoice", "*EXT* FW: Venue", "*EXTERNAL* Fwd: Venue", "[EXT]FW: Venue", "(EXT) FW: Venue",
                    "[EXTERNAL] EXTERNAL: [dev] FW: Release", "External email: FW: Venue", "**URGENT** FW: Venue"]
    for subject in forwards { #expect(ForwardSubject.isForward(subject), "\(subject)") }
    let others = ["EXTERNAL: Venue", "EXTERNAL: RE: FW: Venue", "*EXT* RE: Venue", "External: review notes",
                  "Caution: wet floor", "(no subject)", "*Urgent* Venue: update", "External audit: Q3",
                  "**URGENT** RE: Venue"]
    for subject in others { #expect(!ForwardSubject.isForward(subject), "\(subject)") }
}

@Test func rightToLeftAndGreekForwardSubjectsAreRecognized() {
    let hebrew = "\u{5D4}\u{5D5}\u{5E2}\u{5D1}\u{5E8}: \u{5D7}\u{5D5}\u{5D6}\u{5D4}"
    let greek = "\u{3A0}\u{3A1}\u{398}: \u{3A3}\u{3CD}\u{3BC}\u{3B2}\u{3B1}\u{3C3}\u{3B7}"
    let arabic = "\u{625}\u{639}\u{627}\u{62F}\u{629} \u{62A}\u{648}\u{62C}\u{64A}\u{647}: \u{639}\u{642}\u{62F}"
    for subject in [hebrew, greek, arabic, "\u{200F}" + hebrew, "EXTERNAL: " + greek] {
        #expect(ForwardSubject.isForward(subject), "\(subject)")
    }
    let hebrewReply = "\u{5D4}\u{5E9}\u{5D1}: \u{5D7}\u{5D5}\u{5D6}\u{5D4}"
    let greekReply = "\u{391}\u{3A0}: \u{3A3}\u{3CD}\u{3BC}\u{3B2}\u{3B1}\u{3C3}\u{3B7}"
    let arabicReply = "\u{631}\u{62F}: \u{639}\u{642}\u{62F}"
    for subject in [hebrewReply, greekReply, arabicReply] { #expect(!ForwardSubject.isForward(subject), "\(subject)") }
    #expect(ForwardSubject.isForward("\u{5D4}\u{5E2}\u{5D1}\u{5E8}: \u{5D7}\u{5D5}\u{5D6}\u{5D4}"), "Outlook's shorter Hebrew prefix")
}

@Test func nordicVSIsAForwardOnlyFromANorwegianOrDanishSender() {
    #expect(ForwardSubject.isForward("VS: Kontrakt", from: "kari@firma.no"))
    #expect(ForwardSubject.isForward("VS: Kontrakt", from: "Lars@Firma.DK"))
    #expect(ForwardSubject.isForward("[EXT] VS: Kontrakt", from: "kari@post.example.no"))
    #expect(!ForwardSubject.isForward("VS: Sopimus", from: "matti@yritys.fi"), "Finnish VS: is a reply")
    #expect(!ForwardSubject.isForward("VS: Sopimus"))
    #expect(!ForwardSubject.isForward("VS Code: release notes", from: "kari@firma.no"))
    #expect(!ForwardSubject.isForward("VS Code release", from: "kari@firma.no"))
    #expect(!ForwardSubject.isForward("SV: VS: Kontrakt", from: "kari@firma.no"), "a reply to a forward")
    #expect(!ForwardSubject.isForward("VS: Kontrakt", from: "kari@firma.no.example.com"))
}

@Test func outlookForwardWithACommentStaysExpanded() {
    let forward = sanitized(outlookForward, forward: true)
    #expect(!forward.hasQuotedText)
    #expect(!forward.bodyHTML.contains("<details"))
    #expect(forward.bodyHTML.contains("The venue contract is signed."))
    let reply = sanitized(outlookForward)
    #expect(reply.hasQuotedText, "without the hint the same markup is reply history")
}

@Test func outlookForwardWithASignatureAboveTheHeaderStaysExpanded() {
    let html = "<div id=\"Signature\"><div>Dana Ruiz | Example Co</div></div>"
        + "<div id=\"appendonsend\"></div><hr style=\"display:inline-block;width:98%\">"
        + "<div id=\"divRplyFwdMsg\" dir=\"ltr\"><b>From:</b> Billing<br><b>Sent:</b> Monday<br><b>Subject:</b> Invoice</div>"
        + "<div>Amount due: 40.00</div>"
    let forward = sanitized(html, forward: true)
    #expect(!forward.hasQuotedText, "appendonsend, the rule and divRplyFwdMsg are one header")
    #expect(forward.bodyHTML.contains("Amount due: 40.00"))
    #expect(sanitized(html).hasQuotedText)
}

@Test func historyInsideAForwardWithACommentStillFolds() {
    let html = "<div>FYI</div><div id=\"divRplyFwdMsg\"><b>From:</b> Billing<br><b>Sent:</b> Monday</div><div>Amount due</div>"
        + "<div id=\"divRplyFwdMsg\"><b>From:</b> Dana<br><b>Sent:</b> Sunday</div><div>older</div>"
    let s = sanitized(html, forward: true)
    #expect(s.hasQuotedText)
    #expect(s.bodyHTML.contains("<div>Amount due</div><details class=\"oh-quoted\">"))
    #expect(s.bodyHTML.hasSuffix("<div>older</div></details>"))
}

private func isVisible(_ text: String, in s: SanitizedHTML) -> Bool {
    guard let found = s.bodyHTML.range(of: text) else { return false }
    guard let fold = s.bodyHTML.range(of: "<details") else { return true }
    return found.lowerBound < fold.lowerBound
}

private let outlookHistory = "<div>Latest reply text.</div><hr style=\"display:inline-block;width:98%\">"
    + "<div id=\"divRplyFwdMsg\" dir=\"ltr\"><b>From:</b> Billing<br><b>Sent:</b> Monday<br><b>Subject:</b> Invoice</div>"
    + "<div>Older history.</div>"

@Test func outlookHistoryInsideAGmailForwardStillFolds() {
    let header = "<div dir=\"ltr\" class=\"gmail_attr\">---------- Forwarded message ---------<br>From: Dana<br>"
        + "Subject: Invoice</div><br>"
    for comment in ["<div dir=\"ltr\">FYI<br></div>", ""] {
        let html = comment + "<div class=\"gmail_quote\">" + header + "<div>" + outlookHistory + "</div></div>"
        let s = sanitized(html, forward: true)
        #expect(s.hasQuotedText, "comment: \(comment.isEmpty ? "none" : "yes")")
        #expect(isVisible("Latest reply text.", in: s))
        #expect(!isVisible("Older history.", in: s))
        #expect(s.bodyHTML.contains("Older history."))
        let text = PlainTextExtractor.text(fromHTML: html, isForward: true)
        #expect(text.contains("Latest reply text."))
        #expect(!text.contains("Older history."))
    }
}

@Test func outlookHistoryInsideAnAppleMailForwardStillFolds() {
    let html = "<div>FYI</div><div><br><blockquote type=\"cite\"><div>Begin forwarded message:</div>"
        + "<div><b>From:</b> Dana</div><br>" + outlookHistory + "</blockquote></div>"
    let s = sanitized(html, forward: true)
    #expect(s.hasQuotedText)
    #expect(isVisible("Latest reply text.", in: s))
    #expect(!isVisible("Older history.", in: s))
}

private let innerOutlookForward = "<div><div id=\"appendonsend\"></div><hr style=\"display:inline-block;width:98%\">"
    + "<div id=\"divRplyFwdMsg\" dir=\"ltr\"><b>From:</b> Carol<br><b>Sent:</b> Monday<br><b>Subject:</b> Venue</div>"
    + "<div>The venue contract is signed.</div>"
    + "<div id=\"divRplyFwdMsg\" dir=\"ltr\"><b>From:</b> Billing<br><b>Sent:</b> Sunday</div><div>Older history.</div></div>"

@Test func outlookForwardInsideAGmailForwardOfAForwardStaysVisible() {
    let header = "<div dir=\"ltr\" class=\"gmail_attr\">---------- Forwarded message ---------<br>From: Dana<br>"
        + "Subject: FW: Venue<br>To: Sam</div><br>"
    for comment in ["<div dir=\"ltr\">FYI<br></div>", ""] {
        let html = comment + "<div class=\"gmail_quote\">" + header + innerOutlookForward + "</div>"
        let s = sanitized(html, forward: true)
        #expect(isVisible("The venue contract is signed.", in: s), "comment: \(comment.isEmpty ? "none" : "yes")")
        #expect(!isVisible("Older history.", in: s))
        #expect(s.bodyHTML.contains("Older history."))
        let text = PlainTextExtractor.text(fromHTML: html, isForward: true)
        #expect(text.contains("The venue contract is signed."))
        #expect(!text.contains("Older history."))
    }
}

@Test func outlookForwardInsideAnAppleMailForwardOfAForwardStaysVisible() {
    let html = "<div>FYI</div><div><br><blockquote type=\"cite\"><div>Begin forwarded message:</div>"
        + "<div><b>From:</b> Dana</div><div><b>Subject:</b> FW: Venue</div><br>" + innerOutlookForward + "</blockquote></div>"
    let s = sanitized(html, forward: true)
    #expect(isVisible("The venue contract is signed.", in: s))
    #expect(!isVisible("Older history.", in: s))
    let text = PlainTextExtractor.text(fromHTML: html, isForward: true)
    #expect(text.contains("The venue contract is signed."))
    #expect(!text.contains("Older history."))
}

@Test func outlookForwardOfAnOutlookForwardStaysVisible() {
    let html = "<div>FYI</div><div id=\"appendonsend\"></div><hr style=\"display:inline-block;width:98%\">"
        + "<div id=\"divRplyFwdMsg\" dir=\"ltr\"><b>From:</b> Dana<br><b>Sent:</b> Tuesday<br><b>Subject:</b> FW: Venue</div>"
        + innerOutlookForward
    let s = sanitized(html, forward: true)
    #expect(isVisible("Dana", in: s))
    #expect(isVisible("The venue contract is signed.", in: s))
    #expect(!isVisible("Older history.", in: s))
    let text = PlainTextExtractor.text(fromHTML: html, isForward: true)
    #expect(text.contains("The venue contract is signed."))
}

@Test func historyInsideAGmailForwardOfAReplyStillFolds() {
    let header = "<div dir=\"ltr\" class=\"gmail_attr\">---------- Forwarded message ---------<br>From: Dana<br>"
        + "Subject: RE: FW: Venue</div><br>"
    let html = "<div class=\"gmail_quote\">" + header + "<div>" + outlookHistory + "</div></div>"
    let s = sanitized(html, forward: true)
    #expect(s.hasQuotedText)
    #expect(isVisible("Latest reply text.", in: s))
    #expect(!isVisible("Older history.", in: s))
}

@Test func outlookForwardWithoutACommentFoldsItsNestedHistory() {
    let html = "<div id=\"appendonsend\"></div><hr style=\"display:inline-block;width:98%\">"
        + "<div id=\"divRplyFwdMsg\" dir=\"ltr\"><b>From:</b> Carol<br><b>Sent:</b> Monday<br><b>Subject:</b> Venue</div>"
        + "<div>The venue contract is signed.</div>"
        + "<div id=\"divRplyFwdMsg\" dir=\"ltr\"><b>From:</b> Dana<br><b>Sent:</b> Sunday</div><div>Older question.</div>"
    let s = sanitized(html, forward: true)
    #expect(s.hasQuotedText)
    #expect(isVisible("Carol", in: s), "the forward header itself stays")
    #expect(isVisible("The venue contract is signed.", in: s))
    #expect(!isVisible("Older question.", in: s))
    #expect(s.bodyHTML.hasSuffix("<div>Older question.</div></details>"))
    let single = "<div id=\"divRplyFwdMsg\"><b>From:</b> Carol<br><b>Sent:</b> Monday</div><div>The venue contract is signed.</div>"
    let plain = sanitized(single, forward: true)
    #expect(!plain.hasQuotedText, "a forward with no comment and no history shows everything")
    #expect(plain.bodyHTML.contains("The venue contract is signed."))
}

@Test func desktopOutlookForwardWithACommentStaysExpanded() {
    let html = "<div class=\"WordSection1\"><p>See below.</p><div><div style=\"border:none;border-top:solid #E1E1E1 1.0pt\">"
        + "<p><b>From:</b> Sam<br><b>Sent:</b> Monday<br><b>Subject:</b> Plan</p></div></div><p>The plan is final.</p></div>"
    #expect(!sanitized(html, forward: true).hasQuotedText)
    #expect(sanitized(html).hasQuotedText)
}

@Test func forwardHintOnlyAppliesToTheReader() {
    let s = HTMLSanitizer.sanitize(outlookForward, options: SanitizerOptions(mode: .compose, isForward: true))
    #expect(!s.hasQuotedText)
    #expect(!s.bodyHTML.contains("<details"))
}

@Test func rendererPassesTheForwardHintAndKeysTheCacheOnIt() {
    let content = MessageContent(html: outlookForward, text: nil)
    let renderer = MessageRenderer()
    guard case .html(let forward) = renderer.render(content, context: RenderContext(isForward: true)),
          case .html(let reply) = renderer.render(content, context: RenderContext()) else {
        Issue.record("expected HTML")
        return
    }
    #expect(!forward.hasQuotedText)
    #expect(reply.hasQuotedText)
    let key = MessageKey(account: AccountID(rawValue: 1), rowID: 1, gmailMessageID: GmailMessageID("m1"))
    let plain = renderer.cacheKey(for: key, context: RenderContext())
    let hinted = renderer.cacheKey(for: key, context: RenderContext(isForward: true))
    #expect(plain != hinted)
    #expect(plain.stableName != hinted.stableName)
    #expect(plain != renderer.cacheKey(for: key, context: RenderContext(inlineContentIDs: ["logo@example.com"])))
}

@Test func theCacheNameChangesWithTheKnownInlineParts() {
    let renderer = MessageRenderer()
    let key = MessageKey(account: AccountID(rawValue: 1), rowID: 1, gmailMessageID: GmailMessageID("m1"))
    func name(_ ids: Set<String>?) -> String {
        renderer.cacheKey(for: key, context: RenderContext(inlineContentIDs: ids)).stableName
    }
    let names = [name(nil), name([]), name(["logo@example.com"]), name(["logo@example.com", "chart@example.com"])]
    #expect(Set(names).count == names.count, "each set of known parts has its own name")
    #expect(name(["logo@example.com", "chart@example.com"]) == name(["chart@example.com", "logo@example.com"]))
    #expect(!name(nil).contains("-cid"), "without known parts the name format is unchanged")
}

@Test func plainTextExtractionKeepsAForwardVisible() {
    let forward = PlainTextExtractor.text(fromHTML: outlookForward, isForward: true)
    #expect(forward.contains("The venue contract is signed."))
    #expect(!PlainTextExtractor.text(fromHTML: outlookForward).contains("The venue contract is signed."))
}

@Test func cidPictureWithoutAPartShowsItsAltText() {
    let html = "<p>Logo below.</p><img src=\"cid:missing-logo@example.com\" alt=\"Company logo\" width=\"120\" height=\"40\">"
        + "<img src=\"cid:Chart@Example.com\" alt=\"Chart\">"
    let s = sanitized(html, inlineIDs: ["<chart@example.com>", "other@example.com"])
    #expect(s.bodyHTML.contains("<span class=\"oh-placeholder\">Company logo</span>"))
    #expect(!s.bodyHTML.contains("missing-logo"))
    #expect(s.bodyHTML.contains("src=\"\(URLPolicy.inlinePartScheme):Chart@Example.com\""), "a part that matches ignoring case stays")
    #expect(s.inlineContentIDs == ["Chart@Example.com"])
    let unknown = sanitized(html)
    #expect(unknown.bodyHTML.contains("missing-logo"), "without the message's parts every cid: stays as before")
    let empty = sanitized("<p>x</p><img src=\"cid:a@b\" alt=\"\"><table><tr><td background=\"cid:a@b\">y</td></tr></table>", inlineIDs: [])
    #expect(!empty.bodyHTML.contains("a@b"))
    #expect(!empty.bodyHTML.contains("<img"))
}
