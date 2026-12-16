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
            .fixture("attached", minutes: 0, body: body(text: "Part one", warnings: ["body part stored as an attachment"])),
        ], account: account, generation: 1)

        #expect(ids(try firstBatch(store, account)) == ["joined", "amp", "split", "blank-html", "empty", "warned",
                                                        "attached"])
    }

    @Test func afterVersionTwoOnlyBodiesMissingAPartGmailSentAsAnAttachmentAreNamed() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([
            .fixture("garbled", minutes: 4, body: body(text: Self.c1Apostrophe)),
            .fixture("attached", minutes: 3, body: body(text: "Part one", warnings: ["body part stored as an attachment"])),
            .fixture("empty", minutes: 2, body: body()),
            .fixture("fine", minutes: 1, body: body(text: "Fine", html: "<p>Fine</p>")),
        ], account: account, generation: 1)
        let previous = MailStore.bodyRepairTask(account, version: 2)
        try store.write { db in
            try db.execute(sql: "INSERT INTO maintenance_tasks (task, state, cursor, updated_at) VALUES (?, 'done', NULL, 0)",
                           arguments: [previous])
        }

        let batch = try firstBatch(store, account)
        #expect(ids(batch) == ["attached"], "what version 2 named is not downloaded again")
        #expect(batch.withStoredBody == [GmailMessageID("attached")])
        try store.completeBodyRepairBatch(batch, account: account)
        #expect(try store.bodyRepairBatch(account: account, scanLimit: 100, candidateLimit: 100) == nil)
    }

    // What a reader that took UTF-8 bytes for windows-1252 shows; the five bytes cp1252 leaves undefined become C1
    // controls, as browsers decode them
    static func readAsCP1252(_ text: String) -> String {
        String(String.UnicodeScalarView(Data(text.utf8).map { byte -> Unicode.Scalar in
            if byte >= 0x80, byte <= 0x9F, let mapped = String(data: Data([byte]), encoding: .windowsCP1252)?.unicodeScalars.first,
               mapped.value > 0xFF {
                return mapped
            }
            return Unicode.Scalar(byte)
        }))
    }

    static let nonLatin = [
        "cyrillic": "\u{43F}\u{440}\u{438}\u{432}\u{435}\u{442}", "greek": "10 k\u{3A9}", "cjk": "\u{4E2D}\u{6587}",
        "japanese": "\u{65E5}\u{672C}\u{8A9E}", "korean": "\u{D55C}\u{AD6D}\u{C5B4}", "hebrew": "\u{5E9}\u{5DC}\u{5D5}\u{5DD}",
        "arabic": "\u{645}\u{631}\u{62D}\u{628}\u{627}", "emoji": "Hi \u{1F600}", "bom": "\u{FEFF}Hello",
        "viet-o": "ph\u{1A1}", "viet-u": "\u{1B0}", "viet-a": "\u{1EA1}", "viet-e": "\u{1EBF}", "thai": "\u{E2A}\u{E27}",
        "romanian": "\u{219}tiin\u{21B}\u{103}",
    ]

    static let correctText = [
        "french": "R\u{C9}SUM\u{C9} DE L\u{2019}\u{C9}T\u{C9}\u{A0}: CAF\u{C9}\u{2026}\u{201D} JOS\u{C9}\u{2019}S \u{AB}\u{A0}\u{C7}A\u{A0}\u{BB} "
            + "\u{CE}LE NA\u{CF}VE voil\u{E0}\u{2026}\u{201D} d\u{E9}j\u{E0}\u{2026}\u{BB} r\u{E9}gl\u{E9}\u{2026}\u{201D} C\u{153}ur \u{152}uvre",
        "spanish": "ESPA\u{D1}A A\u{D1}O S\u{CD}\u{2026} AQU\u{CD}\u{201D} est\u{E1}\u{BB}",
        "italian": "Perch\u{E9} \u{E8} cos\u{EC}, PI\u{D9}\u{2026} CAFF\u{C8}\u{201D} COS\u{CC}\u{2026}\u{201D} \u{C8} vero, citt\u{E0}",
        "german": "Gr\u{FC}\u{DF}e aus M\u{FC}nchen \u{2013} \u{C4}rger, \u{D6}l, \u{DC}bel, \u{201E}Zitat\u{201C} \u{BB}Buch\u{AB} Ma\u{DF}",
        "portuguese": "S\u{E3}o Paulo, N\u{C3}O ENVIAR, a\u{E7}\u{E3}o, cora\u{E7}\u{E3}o, \u{C0} tarde, voc\u{EA}, av\u{F4}",
        "danish": "Bl\u{E5}b\u{E6}rgr\u{F8}d, \u{C6}BLE, TR\u{C6}\u{2019}s, \u{D8}\u{2026} S\u{D8}\u{A0}, \u{C5}rhus, TR\u{C6}\u{2026}\u{201D}",
        "norwegian": "Sm\u{F8}rbr\u{F8}d, Bj\u{F8}rn, BJ\u{D8}RN\u{2019}S, \u{D8}l, \u{C5}l",
        "swedish": "Sm\u{F6}rg\u{E5}sbord, \u{C5}ngstr\u{F6}m, \u{D6}rebro, \u{C5}\u{C4}\u{D6}",
        "icelandic": "\u{DE}\u{F3}r\u{F0}ur, \u{DE}A\u{D0}\u{2026}, ME\u{D0}\u{201D} VI\u{D0}\u{2019} \u{DE}A\u{D0}\u{A0}, Gu\u{F0}r\u{FA}n",
        "finnish": "Hyv\u{E4}\u{E4} p\u{E4}iv\u{E4}\u{E4}, \u{C4}\u{E4}nekoski",
        "vietnamese": "Ti\u{1EBF}ng Vi\u{1EC7}t, H\u{E0} N\u{1ED9}i, ph\u{1EDF}, ng\u{1B0}\u{1EDD}i, \u{1A0}N, \u{1AF}U, \u{110}\u{E0} N\u{1EB5}ng",
        "vietnamese-nfd": "Tie\u{302}\u{301}ng Vie\u{323}\u{302}t, Ha\u{300} No\u{323}\u{302}i, pho\u{31B}\u{309}, \u{110}a\u{300} Na\u{306}\u{303}ng",
        "polish": "Za\u{17C}\u{F3}\u{142}\u{107} g\u{119}\u{15B}l\u{105} ja\u{17A}\u{144}, \u{141}\u{D3}D\u{179}, Krak\u{F3}w",
        "czech": "P\u{159}\u{ED}li\u{161} \u{17E}lu\u{165}ou\u{10D}k\u{FD} k\u{16F}\u{148} \u{FA}p\u{11B}l \u{10F}\u{E1}belsk\u{E9} \u{F3}dy, \u{10C}ESK\u{C1}",
        "romanian": "\u{218}tiin\u{21B}\u{103}, \u{21B}ar\u{103}, \u{218}I, m\u{E2}ine, \u{EE}nc\u{103}",
        "turkish": "\u{130}stanbul, A\u{11E}A\u{C7}\u{2019}TA, \u{E7}i\u{E7}ek, \u{15E}EH\u{130}R",
        "symbols": "\u{A3}5 \u{A9}2024 25\u{B0}C \u{BD} \u{B5}s \u{B7} 1920\u{D7}1080 3 \u{D7} 4 k\u{3A9} \u{2122} \u{AE} \u{A7}",
    ]

    @Test func picksNonLatinTextAWrongCharsetLeftBehindAndLeavesCorrectTextAlone() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        var fixtures: [MessageUpsert] = []
        var minute = 0
        for (name, text) in Self.nonLatin.sorted(by: { $0.key < $1.key }) {
            minute += 1
            fixtures.append(.fixture("bad-\(name)", minutes: 1_000 - minute, body: body(text: Self.readAsCP1252(text))))
        }
        for (name, text) in Self.correctText.sorted(by: { $0.key < $1.key }) {
            minute += 1
            fixtures.append(.fixture("ok-\(name)", minutes: 1_000 - minute, subject: text, body: body(text: text, html: "<p>\(text)</p>")))
        }
        _ = try store.upsertMessages(fixtures, account: account, generation: 1)
        let named = Set(ids(try firstBatch(store, account)))
        #expect(named == Set(Self.nonLatin.keys.map { "bad-\($0)" }), "correct text in the listed languages is never named")
    }

    @Test func aMessageWhoseDownloadFailedIsRetriedAloneAndTheWindowMovesOn() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages((0..<4).map { n in
            MessageUpsert.fixture("m\(n)", minutes: 10 - n, body: body(text: n < 3 ? Self.c1Apostrophe : "fine"))
        }, account: account, generation: 1)
        let first = try #require(try store.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 5))
        #expect(ids(first) == ["m0", "m1"] && first.attempts == 0)
        try store.retryBodyRepairBatch(first, failed: [GmailMessageID("m1")], account: account)

        let retry = try #require(try store.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 5))
        #expect(ids(retry) == ["m1"] && retry.attempts == 1 && retry.withStoredBody == [GmailMessageID("m1")])
        try store.retryBodyRepairBatch(retry, failed: [GmailMessageID("m1")], account: account)
        let again = try #require(try store.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 5))
        #expect(ids(again) == ["m1"] && again.attempts == 2)
        try store.completeBodyRepairBatch(again, account: account)

        let next = try #require(try store.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 5))
        #expect(ids(next) == ["m2"] && next.attempts == 0, "the scan resumes after the first window")
        try store.completeBodyRepairBatch(next, account: account)
        let last = try #require(try store.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 5))
        #expect(last.candidates.isEmpty && last.reachedEnd)
        try store.completeBodyRepairBatch(last, account: account)
        #expect(try store.bodyRepairBatch(account: account, scanLimit: 2, candidateLimit: 5) == nil)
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
        #expect(MailStore.bodyRepairTask(account).hasPrefix("repair.body.v3."))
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
            .fixture("blanked", minutes: 1, body: body(text: "Kept too", html: "<p>Kept too</p>")),
            .fixture("part", minutes: 0, body: body(text: "Both parts", html: "<p>Both parts</p>")),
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
            .fixture("blanked", minutes: 1, history: 2, body: body(text: " ", html: "<html><body><div>&nbsp;</div></body></html>")),
            .fixture("part", minutes: 0, history: 2, body: body(text: "One part", html: "<p>One part</p>",
                                                                  warnings: ["body part stored as an attachment"])),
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
        let blanked = try stored("blanked")
        #expect(blanked.body?.text == "Kept too" && blanked.fetchedAt == 1, "nor by HTML that shows nothing")
        let part = try stored("part")
        #expect(part.body?.text == "Both parts" && part.fetchedAt == 1, "nor by a parse that left out a part")
        #expect(try store.message(account: account, gmailMessageID: GmailMessageID("gone")) == nil,
                "a message no longer stored is not added back")
    }

    @Test func localStateSurvivesTheRepair() throws {
        let f = try MutationFixture()
        _ = try f.upsert([
            .fixture("m1", thread: "t1", minutes: 3, labels: ["INBOX", "UNREAD"], body: body(text: Self.c1Apostrophe)),
            .fixture("m2", thread: "t2", minutes: 2, labels: ["INBOX", "UNREAD"], body: body(text: Self.c1Apostrophe)),
            .fixture("m3", thread: "t3", minutes: 1, labels: ["INBOX", "UNREAD"], body: body(text: Self.c1Apostrophe)),
        ])
        let t1 = try f.ref("t1")
        let t2 = try f.ref("t2")
        let t3 = try f.ref("t3")
        _ = try f.store.apply(.star([t1]), origin: .app)
        _ = try f.store.apply(.markRead([t1]), origin: .app)
        let wake = Date().addingTimeInterval(86_400)
        _ = try f.store.apply(.snooze([t2], until: wake), origin: .app)
        _ = try f.store.apply(.archive([t3]), origin: .app)
        #expect(try f.inbox() == ["t1"])

        let fixed = "I don\u{2019}t know"
        let repaired = try f.store.applyBodyRepair(["m1", "m2", "m3"].enumerated().map { index, id in
            MessageUpsert.fixture(id, thread: "t\(index + 1)", minutes: 3 - index, labels: ["INBOX", "UNREAD"], history: 2,
                     body: body(text: fixed))
        }, account: f.account)

        #expect(repaired == 3)
        for id in ["m1", "m2", "m3"] {
            let message = try #require(try f.store.message(account: f.account, gmailMessageID: GmailMessageID(id)))
            #expect(try f.store.body(message.id)?.text == fixed)
        }
        let m1 = try f.effective("m1")
        #expect(m1.contains("STARRED") && !m1.contains("UNREAD"), "a pending star and read stay")
        #expect(try f.snoozeRow("t2")?["status"] as String? == "active" && f.store.thread(t2)?.snoozedUntil != nil)
        #expect(try f.inbox() == ["t1"], "the snoozed and the archived thread stay out of the inbox")
        #expect(try !f.ops([.pending]).isEmpty, "pending actions are left to send")
    }

    @Test func aNewerStoredHistoryKeepsItsLabels() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([.fixture("m", minutes: 1, labels: ["INBOX", "STARRED"], snippet: "newer", history: 5,
                                               body: body(text: Self.c1Apostrophe))], account: account, generation: 1)
        let fixed = "I don\u{2019}t know"
        let repaired = try store.applyBodyRepair([.fixture("m", minutes: 1, labels: ["INBOX"], snippet: "older", history: 2,
                                                           body: body(text: fixed))], account: account)
        #expect(repaired == 1)
        let message = try #require(try store.message(account: account, gmailMessageID: GmailMessageID("m")))
        #expect(try store.body(message.id)?.text == fixed, "a body does not change on the server, so it is written")
        #expect(message.isStarred && message.snippet == "newer", "labels and snippet from the newer history stay")
    }

    @Test func aSentCopyIsRepairedAndStaysSent() throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([.fixture("sent", minutes: 1, labels: ["SENT"], from: "me@example.com", fromName: "Me",
                                               body: body(text: Self.viaCP1252))], account: account, generation: 1)
        #expect(ids(try firstBatch(store, account)) == ["sent"])
        let fixed = "It\u{2019}s ready"
        _ = try store.applyBodyRepair([.fixture("sent", minutes: 1, labels: ["SENT"], from: "me@example.com", fromName: "Me",
                                                history: 2, body: body(text: fixed))], account: account)
        let message = try #require(try store.message(account: account, gmailMessageID: GmailMessageID("sent")))
        #expect(try store.body(message.id)?.text == fixed)
        #expect(message.labelIDs.contains(GmailLabelID("SENT")) && message.isFromMe && !message.isDraft)
    }
}
