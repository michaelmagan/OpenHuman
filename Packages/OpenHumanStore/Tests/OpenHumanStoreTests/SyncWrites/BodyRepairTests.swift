import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct BodyRepairTests {
    // What "It’s" became when UTF-8 under a Western label was decoded as labelled
    static let viaCP1252 = "It\u{E2}\u{20AC}\u{2122}s ready"
    static let viaLatin1 = "It\u{E2}\u{80}\u{99}s ready"
    // What cp1252 "don’t" (byte 0x92) became when read as iso-8859-1: an invisible C1 control
    static let c1Apostrophe = "I don\u{92}t know"
    static let french = "L\u{2019}\u{E9}t\u{E9}\u{A0}: caf\u{E9}\u{2019}s \u{E0}\u{2026} tr\u{E8}s bien \u{AB}\u{A0}d\u{E9}j\u{E0}\u{A0}\u{BB}"
    static let spanish = "\u{BF}Qu\u{E9} tal, se\u{F1}or? \u{A1}Ol\u{E9}! El ni\u{F1}o est\u{E1} aqu\u{ED} \u{2014} a\u{F1}o 2026"

    private func body(text: String? = nil, html: String? = nil, warnings: [String] = []) -> MessageBodyUpsert {
        MessageBodyUpsert(html: html, text: text, hasCalendarInvite: false, decodeWarnings: warnings, searchText: text ?? "")
    }

    private func ids(_ batch: BodyRepairBatch?) -> [String] { batch?.candidates.map(\.rawValue) ?? [] }

    private func firstBatch(_ store: MailStore, _ account: AccountID) throws -> BodyRepairBatch {
        try #require(try store.bodyRepairBatch(account: account, scanLimit: 100, candidateLimit: 100))
    }

    @Test func picksTextAWrongCharsetLeftBehindNewestFirst() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([
            .fixture("text", minutes: 20, body: body(text: Self.viaCP1252)),
            .fixture("c1", minutes: 19, body: body(text: Self.c1Apostrophe, html: "<p>\(Self.c1Apostrophe)</p>")),
            .fixture("c1-subject", minutes: 18, subject: "Don\u{92}t forget"),
            .fixture("html", minutes: 17, body: body(text: "It is ready", html: "<p>Caf\u{C3}\u{A9} at nine</p>")),
            .fixture("subject", minutes: 16, subject: "Lunch \u{E2}\u{20AC}\u{201C} today"),
            .fixture("sender", minutes: 15, fromName: "Jos\u{C3}\u{A9} Example"),
            .fixture("latin1", minutes: 14, body: body(text: Self.viaLatin1)),
            .fixture("pound", minutes: 13, body: body(text: "Total \u{C2}\u{A3}5")),
            .fixture("clean", minutes: 12, body: body(text: "It\u{2019}s caf\u{E9} cr\u{E8}me \u{2013} \u{A3}5")),
            .fixture("french", minutes: 11, fromName: "Ren\u{E9}e Lef\u{E8}vre",
                     subject: "R\u{E9}sum\u{E9} de l\u{2019}\u{E9}t\u{E9}\u{A0}:",
                     body: body(text: Self.french, html: "<p>O\u{F9} est le caf\u{E9}\u{A0}? Voil\u{E0}\u{2026} \(Self.french)</p>")),
            .fixture("spanish", minutes: 10, fromName: "Jos\u{E9} N\u{FA}\u{F1}ez", subject: "Ma\u{F1}ana",
                     body: body(text: Self.spanish, html: "<p>\(Self.spanish)</p>")),
            .fixture("german", minutes: 9, body: body(text: "Gr\u{FC}\u{DF}e aus M\u{FC}nchen \u{2013} \u{C4}rger, \u{C5}sa")),
            .fixture("portuguese", minutes: 8, subject: "N\u{C3}O ENVIAR", body: body(text: "S\u{C3}O PAULO")),
            .fixture("draft", minutes: 2, labels: ["DRAFT"], body: body(text: Self.viaCP1252)),
        ], account: account, generation: 1)
        #expect(try store.message(account: account, gmailMessageID: GmailMessageID("draft"))?.isDraft == true)
        let other = try store.addAccount(email: "other@example.com", displayName: "Other", scopes: ["gmail.readonly"])
        try store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: other, removeMissing: false)
        _ = try store.upsertMessages([.fixture("elsewhere", minutes: 30, body: body(text: Self.c1Apostrophe))],
                                     account: other, generation: 1)

        let batch = try firstBatch(store, account)
        #expect(ids(batch) == ["text", "c1", "c1-subject", "html", "subject", "sender", "latin1", "pound"],
                "correct French, Spanish, German and Portuguese text is not named")
        #expect(batch.withStoredBody == Set(["text", "c1", "html", "latin1", "pound"].map { GmailMessageID($0) }),
                "headers only for the rest")
        #expect(batch.reachedEnd)
        #expect(try store.bodyRepairBatch(account: account, scanLimit: 100, candidateLimit: 100) == batch,
                "nothing moves until the batch is completed")
        try store.completeBodyRepairBatch(batch, account: account)
        #expect(try store.bodyRepairBatch(account: account, scanLimit: 100, candidateLimit: 100) == nil, "done")
        #expect(ids(try store.bodyRepairBatch(account: other, scanLimit: 100, candidateLimit: 100)) == ["elsewhere"],
                "each account has its own pass")
    }

    @Test func picksBodiesBuiltFromTheWrongParts() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        var amp = MessageUpsert.fixture("amp", minutes: 9, body: body(text: "Order shipped", html: "<p>Order shipped</p>"))
        amp.attachments = [AttachmentUpsert(partID: "1", filename: "", mimeType: "text/x-amp-html", size: 40, isInline: false)]
        var report = MessageUpsert.fixture("report", minutes: 1, body: body(text: "See the file", html: "<p>See the file</p>"))
        report.attachments = [AttachmentUpsert(partID: "2", filename: "data.csv", mimeType: "text/csv", size: 40, isInline: false)]
        _ = try store.upsertMessages([
            .fixture("joined", minutes: 10, body: body(text: "Hello\n\nHello",
                                                       html: "<div style=\"white-space:pre-wrap\">Hello</div><hr><p>Hello</p>")),
            amp,
            .fixture("split", minutes: 8, body: body(html: "<html><body>a</body></html><hr><html><body>b</body></html>")),
            .fixture("blank-html", minutes: 7, body: body(
                text: "Real words", html: "<html><head><style>p{}</style></head><body><div>&nbsp;<br></div></body></html>")),
            .fixture("empty", minutes: 6, body: body()),
            .fixture("warned", minutes: 5, body: body(text: "Fine", warnings: ["charset:unknown x-foo; used windows-1252"])),
            .fixture("newsletter", minutes: 4, body: body(text: "Top Bottom", html: "<p>Top</p><hr><p>Bottom</p>")),
            .fixture("reply", minutes: 3, body: body(text: "Thanks!", html: "<div dir=\"ltr\">Thanks!</div>")),
            .fixture("picture", minutes: 2, body: body(text: "[photo]", html: "<div><img src=\"cid:a\"></div>")),
            report,
        ], account: account, generation: 1)

        #expect(ids(try firstBatch(store, account)) == ["joined", "amp", "split", "blank-html", "empty", "warned"])
    }

    @Test func resumesAfterAQuitAndSkipsMailStoredAfterThePassBegan() throws {
        let (store, dir) = try openTemp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let account = try store.addAccount(email: "me@example.com", displayName: "Me", scopes: ["gmail.readonly"])
        try store.upsertLabels(OpenHumanStoreTesting.systemLabels, account: account, removeMissing: false)
        _ = try store.upsertMessages((0..<5).map { n in
            MessageUpsert.fixture("old-\(n)", minutes: 10 - n, body: body(text: n.isMultiple(of: 2) ? Self.c1Apostrophe : "fine"))
        }, account: account, generation: 1)

        let first = try #require(try store.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 1))
        #expect(ids(first) == ["old-0"])
        try store.completeBodyRepairBatch(first, account: account)
        _ = try store.upsertMessages([.fixture("later", minutes: 1, body: body(text: Self.c1Apostrophe))],
                                     account: account, generation: 1)
        let interrupted = try #require(try store.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 1))
        #expect(ids(interrupted) == ["old-2"])
        try store.close()

        let (again, _) = try openTemp(dir: dir)
        defer { try? again.close() }
        var seen: [String] = []
        var steps = 0
        while let batch = try again.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 1) {
            seen += ids(batch)
            try again.completeBodyRepairBatch(batch, account: account)
            steps += 1
            try #require(steps < 20)
        }
        #expect(seen == ["old-2", "old-4"], "the unfinished step is read again; mail stored later is not scanned")
        #expect(try again.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 1) == nil)
    }

    @Test func theRepairRunsOncePerVersion() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([.fixture("bad", minutes: 5, body: body(text: Self.c1Apostrophe))],
                                     account: account, generation: 1)
        let batch = try firstBatch(store, account)
        #expect(ids(batch) == ["bad"])
        try store.completeBodyRepairBatch(batch, account: account)
        _ = try store.upsertMessages([.fixture("worse", minutes: 1, body: body(text: Self.viaCP1252))],
                                     account: account, generation: 1)
        #expect(try store.bodyRepairBatch(account: account, scanLimit: 100, candidateLimit: 100) == nil,
                "a finished version never starts again")
        let task = try store.read { try String.fetchOne($0, sql: "SELECT state FROM maintenance_tasks WHERE task = ?",
                                                        arguments: [MailStore.bodyRepairTask(account)]) }
        #expect(task == "done")
        #expect(MailStore.bodyRepairTask(account).hasPrefix("repair.body.v2."))
    }

    @Test func anAccountWithNoMailFinishesAtOnce() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let batch = try #require(try store.bodyRepairBatch(account: account, scanLimit: 10, candidateLimit: 5))
        #expect(batch.candidates.isEmpty && batch.reachedEnd)
        try store.completeBodyRepairBatch(batch, account: account)
        #expect(try store.bodyRepairBatch(account: account, scanLimit: 10, candidateLimit: 5) == nil)
    }

    @Test func applyingWritesOnlyBodiesThatReadDifferently() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let fixed = "I don\u{2019}t know"
        let duplicated = "<div style=\"white-space:pre-wrap\">Hello there</div><hr><p>Hello there</p>"
        _ = try store.upsertMessages([
            .fixture("c1", minutes: 5, snippet: "I don t know", body: body(text: Self.c1Apostrophe,
                                                                         html: "<p>\(Self.c1Apostrophe)</p>")),
            .fixture("joined", minutes: 4, body: body(text: "Hello there\n\nHello there", html: duplicated)),
            .fixture("same", minutes: 3, body: body(text: "Unchanged", html: "<p>Unchanged</p>")),
            .fixture("emptied", minutes: 2, body: body(text: "Kept words", html: "<p>Kept words</p>")),
        ], account: account, generation: 1)
        try store.write { try $0.execute(sql: "UPDATE message_bodies SET fetched_at = 1") }
        func hits(_ phrase: String) throws -> Int {
            try store.search(try store.parseSearch("\"\(phrase)\""), accounts: [account], after: nil, limit: 20).hits.count
        }
        func stored(_ id: String) throws -> (body: MessageBody?, fetchedAt: Int64?) {
            let message = try #require(try store.message(account: account, gmailMessageID: GmailMessageID(id)))
            let fetchedAt = try store.read {
                try Int64.fetchOne($0, sql: "SELECT fetched_at FROM message_bodies WHERE mid = ?",
                                   arguments: [message.id.rawValue])
            }
            return (try store.body(message.id), fetchedAt)
        }
        #expect(try hits(fixed) == 0)

        let repaired = try store.applyBodyRepair([
            .fixture("c1", minutes: 5, snippet: "I don\u{2019}t know", history: 2,
                     body: body(text: fixed, html: "<p>\(fixed)</p>")),
            .fixture("joined", minutes: 4, history: 2, body: body(text: "Hello there", html: "<p>Hello there</p>")),
            .fixture("same", minutes: 3, history: 2, body: body(text: "Unchanged", html: "<p>Unchanged</p>")),
            .fixture("emptied", minutes: 2, history: 2, body: body(text: " ")),
            .fixture("gone", minutes: 1, history: 2, body: body(text: "Deleted meanwhile")),
        ], account: account)

        #expect(repaired == 2)
        let c1 = try stored("c1")
        #expect(c1.body?.text == fixed && c1.body?.html == "<p>\(fixed)</p>" && c1.fetchedAt != 1)
        #expect(try hits(fixed) == 1, "the search index holds the repaired text")
        #expect(try store.message(account: account, gmailMessageID: GmailMessageID("c1"))?.snippet == "I don\u{2019}t know")
        let joined = try stored("joined")
        #expect(joined.body?.html == "<p>Hello there</p>" && joined.body?.text == "Hello there",
                "a body that differs only in which parts were chosen is rewritten")
        #expect(try stored("same").fetchedAt == 1, "a body that reads the same is not written")
        let emptied = try stored("emptied")
        #expect(emptied.body?.text == "Kept words" && emptied.fetchedAt == 1, "a body is never replaced by nothing")
        #expect(try store.message(account: account, gmailMessageID: GmailMessageID("gone")) == nil,
                "a message no longer stored is not added back")
    }
}
