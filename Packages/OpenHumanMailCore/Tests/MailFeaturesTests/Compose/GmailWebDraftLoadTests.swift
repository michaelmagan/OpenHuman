import Foundation
import MailFakes
import MailModel
import MailRender
import OpenHumanCore
import Testing
@testable import MailFeatures

// A reply started in Gmail web stores its quote as <div class="gmail_quote"> without our marker. Opening and editing
// the draft here must carry that quote as it was, not import it as editable paragraphs.
@MainActor
@Suite(.serialized) struct GmailWebDraftLoadTests {
    static let own = [
        "<div dir=\"ltr\">Sounds good, see you then.<br clear=\"all\"><div><div dir=\"ltr\" ",
        "class=\"gmail_signature\" data-smartmail=\"gmail_signature\">Robin</div></div></div><br>",
    ].joined()

    static let quote = [
        "<div class=\"gmail_quote gmail_quote_container\"><div dir=\"ltr\" class=\"gmail_attr\">",
        "On Thu, Oct 1, 2026 at 9:00 AM Dana &lt;dana@acme.example&gt; wrote:<br></div>",
        "<blockquote class=\"gmail_quote\" style=\"margin:0px 0px 0px 0.8ex\"><table><tr><td>Total</td>",
        "<td>$40</td></tr></table><img src=\"https://images.example/logo.png\" alt=\"Logo\">",
        "<div class=\"gmail_quote\"><div class=\"gmail_attr\">On Wed, Robin wrote:</div>",
        "<blockquote class=\"gmail_quote\">Earlier</blockquote></div></blockquote></div>",
    ].joined()

    @Test func theOutermostGmailQuoteIsSplitOffVerbatim() {
        let split = QuoteSplit.splitHTML(Self.own + Self.quote)
        #expect(split.own == Self.own)
        #expect(split.quote == Self.quote)
    }

    @Test func aDivNamedGmailQuoteInsideOtherMarkupIsNotSplit() {
        let html = "<div dir=\"ltr\">Text<div class=\"gmail_quote\">inside</div></div>"
        let split = QuoteSplit.splitHTML(html)
        #expect(split.own == html)
        #expect(split.quote.isEmpty)
    }

    @Test func ourOwnMarkerStillWins() {
        let ours = "<div class=\"gmail_quote\" data-oh-quote=\"1\"><blockquote>Hi</blockquote></div>"
        let html = "<div>Reply</div>" + ours
        let split = QuoteSplit.splitHTML(html)
        #expect(split.own == "<div>Reply</div>")
        #expect(split.quote == ours)
    }

    @Test func aBlockquoteClassAloneIsNotAQuoteSplit() {
        let html = "<p>Hi</p><blockquote class=\"gmail_quote\">x</blockquote>"
        let split = QuoteSplit.splitHTML(html)
        #expect(split.quote.isEmpty)
    }

    @Test func editingADraftStartedInGmailWebKeepsTheQuotedOriginal() async throws {
        let f = ComposeFixture()
        let content = DraftFields(to: [EmailAddress(name: "Dana", email: "dana@acme.example")], subject: "Re: Totals",
                                  bodyHTML: Self.own + Self.quote, bodyText: "Sounds good, see you then.")
        let (key, _) = try await f.store.createDraft(DraftInput(account: ComposeFixture.work, mode: .new, content: content,
                                                                carriesQuote: true))
        let opened = await f.compose.openDraft(key).value
        let session = try #require(opened)
        await session.settle()
        #expect(session.quotedHTML == Self.quote)
        let ownText = ComposeSerializer.plainText(session.document, signature: nil)
        #expect(ownText.contains("Sounds good"))
        #expect(!ownText.contains("Total"), "the quoted table is not in the editable text")
        #expect(session.quotedText.hasPrefix("On Thu, Oct 1, 2026 at 9:00 AM Dana <dana@acme.example> wrote:"))

        session.updateBody(doc("Sounds good, see you at ten."))
        let body = session.assembledFields().bodyHTML
        #expect(body.hasSuffix(Self.quote), "the quote goes out as Gmail stored it")
        #expect(body.contains("<table>"))
        #expect(body.contains("https://images.example/logo.png"))
    }
}
