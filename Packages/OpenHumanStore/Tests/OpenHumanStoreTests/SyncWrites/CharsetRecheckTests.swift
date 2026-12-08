import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct CharsetRecheckTests {
    // What "It’s" became when UTF-8 under a Western label was decoded as labelled
    static let viaCP1252 = "It\u{E2}\u{20AC}\u{2122}s ready"
    static let viaLatin1 = "It\u{E2}\u{80}\u{99}s ready"

    private func body(text: String? = nil, html: String? = nil) -> MessageBodyUpsert {
        MessageBodyUpsert(html: html, text: text, hasCalendarInvite: false, decodeWarnings: [], searchText: text ?? "")
    }

    private func ids(_ batch: CharsetRecheckBatch?) -> [String] { batch?.candidates.map(\.rawValue) ?? [] }

    @Test func picksMessagesAWrongWesternDecodeLeftBehindNewestFirst() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([
            .fixture("text", minutes: 9, body: body(text: Self.viaCP1252)),
            .fixture("html", minutes: 8, body: body(text: "It is ready", html: "<p>Caf\u{C3}\u{A9} at nine</p>")),
            .fixture("subject", minutes: 7, subject: "Lunch \u{E2}\u{20AC}\u{201C} today"),
            .fixture("sender", minutes: 6, fromName: "Jos\u{C3}\u{A9} Example"),
            .fixture("latin1", minutes: 5, body: body(text: Self.viaLatin1)),
            .fixture("clean", minutes: 4, body: body(text: "It\u{2019}s caf\u{E9} cr\u{E8}me \u{2013} \u{A3}5")),
            .fixture("portuguese", minutes: 3, subject: "N\u{C3}O ENVIAR", body: body(text: "S\u{C3}O PAULO")),
            .fixture("draft", minutes: 2, labels: ["DRAFT"], body: body(text: Self.viaCP1252)),
        ], account: account, generation: 1)
        #expect(try store.message(account: account, gmailMessageID: GmailMessageID("draft"))?.isDraft == true)
        let other = try store.addAccount(email: "other@example.com", displayName: "Other", scopes: ["gmail.readonly"])
        try store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: other, removeMissing: false)
        _ = try store.upsertMessages([.fixture("elsewhere", minutes: 10, body: body(text: Self.viaCP1252))],
                                     account: other, generation: 1)

        let batch = try #require(try store.charsetRecheckBatch(account: account, scanLimit: 100, candidateLimit: 100))
        #expect(ids(batch) == ["text", "html", "subject", "sender", "latin1"])
        #expect(batch.withStoredBody == Set(["text", "html", "latin1"].map { GmailMessageID($0) }), "headers only for the rest")
        #expect(batch.reachedEnd)
        #expect(try store.charsetRecheckBatch(account: account, scanLimit: 100, candidateLimit: 100) == batch,
                "nothing moves until the batch is completed")
        try store.completeCharsetRecheckBatch(batch, account: account)
        #expect(try store.charsetRecheckBatch(account: account, scanLimit: 100, candidateLimit: 100) == nil, "done")
        #expect(ids(try store.charsetRecheckBatch(account: other, scanLimit: 100, candidateLimit: 100)) == ["elsewhere"],
                "each account has its own pass")
    }

    @Test func resumesInSmallStepsAndSkipsMailStoredAfterThePassBegan() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages((0..<5).map { n in
            MessageUpsert.fixture("old-\(n)", minutes: 10 - n, body: body(text: n.isMultiple(of: 2) ? Self.viaCP1252 : "fine"))
        }, account: account, generation: 1)
        var seen: [String] = []
        var steps = 0
        while let batch = try store.charsetRecheckBatch(account: account, scanLimit: 2, candidateLimit: 1) {
            seen += ids(batch)
            try store.completeCharsetRecheckBatch(batch, account: account)
            if steps == 0 {
                _ = try store.upsertMessages([.fixture("later", minutes: 1, body: body(text: Self.viaCP1252))],
                                             account: account, generation: 1)
            }
            steps += 1
            try #require(steps < 20)
        }
        #expect(seen == ["old-0", "old-2", "old-4"], "each candidate once, newest first; mail stored later is not scanned")
        #expect(steps >= 3)
    }

    @Test func anAccountWithNoMailFinishesAtOnce() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let batch = try #require(try store.charsetRecheckBatch(account: account, scanLimit: 10, candidateLimit: 5))
        #expect(batch.candidates.isEmpty && batch.reachedEnd)
        try store.completeCharsetRecheckBatch(batch, account: account)
        #expect(try store.charsetRecheckBatch(account: account, scanLimit: 10, candidateLimit: 5) == nil)
    }
}
