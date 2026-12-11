import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

enum MislabeledFixture {
    static let words = "It\u{2019}s on the \u{201C}agenda\u{201D} \u{2013} see you"

    private static func h(_ n: String, _ v: String) -> GmailHeader { GmailHeader(name: n, value: v) }

    private static func part(_ id: String, _ type: String, _ bytes: Data, charset: String) -> GmailMessagePart {
        GmailMessagePart(partId: id, mimeType: type, filename: "", headers: [h("Content-Type", "\(type); charset=\"\(charset)\"")],
                         body: GmailMessagePartBody(size: bytes.count, data: Base64URL.encode(bytes)))
    }

    // Shaped like an Outlook message whose UTF-8 parts are labelled Windows-1252, the HTML repeating it in a meta tag
    static func payload(subject: String = "Agenda", text: String = words, encoding: String.Encoding = .utf8,
                        messageID: String = "<agenda-1@example.net>") -> GmailMessagePart {
        let html = "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=windows-1252\"></head>"
            + "<body><p>\(text)</p></body></html>"
        return GmailMessagePart(
            partId: "", mimeType: "multipart/alternative", filename: "",
            headers: [h("From", "Sam Rivera <sam@example.net>"), h("To", "me@example.com"), h("Subject", subject),
                      h("Date", "Mon, 12 Oct 2026 09:00:00 +0000"), h("Message-ID", messageID), h("MIME-Version", "1.0"),
                      h("Content-Type", "multipart/alternative; boundary=\"alt\"")],
            body: GmailMessagePartBody(size: 0),
            parts: [part("0", "text/plain", text.data(using: encoding) ?? Data(), charset: "Windows-1252"),
                    part("1", "text/html", html.data(using: encoding) ?? Data(), charset: "Windows-1252")])
    }

    // What the decoder stored for such text before it read UTF-8 under a windows-1252 label as UTF-8
    static func asStoredBefore(_ text: String) -> String {
        let bytes = Data(text.utf8)
        if let decoded = String(data: bytes, encoding: .windowsCP1252) { return decoded }
        return String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
    }
}

@Suite struct CharsetDecodingOnArrivalTests {
    @Test func partsAndSubjectsUnderAWesternLabelArriveReadable() throws {
        let payload = MislabeledFixture.payload(subject: "=?windows-1252?Q?Lunch_it=E2=80=99s_on?=")
        let message = GmailMessage(id: "m1", threadId: "t1", labelIds: ["INBOX"], snippet: "", historyId: "1200",
                                   internalDate: "1789900060000", sizeEstimate: 900, payload: payload)
        let upsert = try GmailMapper.messageUpsert(message, includeBody: true)
        #expect(upsert.headers?.subject == "Lunch it\u{2019}s on")
        #expect(upsert.body?.text == MislabeledFixture.words)
        #expect(upsert.body?.html?.contains("<p>\(MislabeledFixture.words)</p>") == true)
        #expect(upsert.body?.searchText == MislabeledFixture.words)
        #expect(upsert.body?.decodeWarnings.contains(where: { $0.hasSuffix("used utf-8") }) == true)
    }

    @Test func genuineWindows1252PartsStillDecodeAsLabelled() throws {
        let payload = MislabeledFixture.payload(encoding: .windowsCP1252)
        let message = GmailMessage(id: "m2", threadId: "t2", labelIds: ["INBOX"], snippet: "", historyId: "1201",
                                   internalDate: "1789900060000", sizeEstimate: 900, payload: payload)
        let upsert = try GmailMapper.messageUpsert(message, includeBody: true)
        #expect(upsert.body?.text == MislabeledFixture.words)
        #expect(upsert.body?.decodeWarnings.isEmpty == true)
    }
}

@Suite struct CharsetRecheckTests {
    private func harness(cap: Int = 20) throws -> SyncHarness {
        try SyncHarness(settings: SyncSettings(prefetchFullBodies: 0, inviteChecksPerRun: 0, charsetRechecksPerRun: cap))
    }

    private func getMessageCalls(_ h: SyncHarness) async -> Int {
        await h.gmail.callLog.filter { $0 == .getMessage }.count
    }

    // Puts back what an earlier version stored for the message: each text read as windows-1252
    private func storeAsBefore(_ h: SyncHarness, _ id: String, body: Bool) async throws {
        let message = try await h.gmail.getMessage(id: id, format: .full, metadataHeaders: [], priority: .sync)
        var upsert = try GmailMapper.messageUpsert(message, includeBody: body)
        let subject = upsert.headers?.subject ?? ""
        upsert.headers?.subject = MislabeledFixture.asStoredBefore(subject)
        if var stored = upsert.body {
            stored.text = stored.text.map(MislabeledFixture.asStoredBefore)
            stored.html = stored.html.map(MislabeledFixture.asStoredBefore)
            stored.searchText = MislabeledFixture.asStoredBefore(stored.searchText)
            stored.decodeWarnings = []
            upsert.body = stored
        }
        _ = try h.store.upsertMessages([upsert], account: h.account, generation: try h.status().generation)
    }

    private func text(_ h: SyncHarness, _ id: String) throws -> String? {
        let message = try #require(try h.message(id))
        return try h.store.body(message.id)?.text
    }

    private func hits(_ h: SyncHarness, _ phrase: String) throws -> Int {
        try h.store.search(try h.store.parseSearch("\"\(phrase)\""), accounts: [h.account], after: nil, limit: 20).hits.count
    }

    @Test func aMessageStoredGarbledIsDownloadedAgainOnceAndReadsRight() async throws {
        let h = try harness()
        let (garbled, _) = await h.gmail.deliver(payload: MislabeledFixture.payload(), snippet: "See you")
        let (plain, _) = await h.gmail.deliver(subject: "Quarterly numbers")
        try await h.syncer.sync(reason: "launch")
        try await storeAsBefore(h, garbled, body: true)
        try await storeAsBefore(h, plain, body: true)
        #expect(try text(h, garbled) == MislabeledFixture.asStoredBefore(MislabeledFixture.words))
        #expect(try hits(h, "\u{2019}s on the") == 0)

        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await getMessageCalls(h) == 1, "only the garbled message is downloaded again")
        #expect(try text(h, garbled) == MislabeledFixture.words)
        let message = try #require(try h.message(garbled))
        #expect(try h.store.body(message.id)?.html?.contains("<p>\(MislabeledFixture.words)</p>") == true)
        #expect(message.bodyState == .stored)
        #expect(try hits(h, "\u{2019}s on the") == 1, "the search index holds the decoded text")
        #expect(try text(h, plain) == "Synthetic body text.")

        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await getMessageCalls(h) == 0, "the pass is done")
    }

    @Test func aGarbledSubjectIsRefreshedWithoutFetchingABody() async throws {
        let h = try harness()
        let (id, _) = await h.gmail.deliver(payload: MislabeledFixture.payload(subject: "=?windows-1252?Q?Lunch_it=E2=80=99s_on?="))
        try await h.syncer.sync(reason: "launch")
        #expect(try h.message(id)?.subject == "Lunch it\u{2019}s on", "decoded right on arrival")
        try await storeAsBefore(h, id, body: false)
        #expect(try h.message(id)?.subject == "Lunch it\u{E2}\u{20AC}\u{2122}s on")

        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        let after = try #require(try h.message(id))
        #expect(after.subject == "Lunch it\u{2019}s on")
        #expect(after.bodyState == .metadataOnly, "a message without a stored body gets its headers only")
        #expect(await getMessageCalls(h) == 1)
    }

    @Test func genuineTextThatLooksGarbledIsDownloadedOnlyOnce() async throws {
        let h = try harness()
        let sample = "A wrong decode shows \u{E2}\u{20AC} where a quote was"
        let (id, _) = await h.gmail.deliver(payload: MislabeledFixture.payload(text: sample, encoding: .windowsCP1252))
        try await h.syncer.sync(reason: "launch")
        _ = try await BodyFetcher(account: h.account, store: h.store, api: h.gmail).ensureBody(GmailMessageID(id))
        #expect(try text(h, id) == sample, "genuine windows-1252 bytes keep their label")

        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await getMessageCalls(h) == 1)
        #expect(try text(h, id) == sample)
        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await getMessageCalls(h) == 0)
    }

    @Test func theRecheckIsCappedPerRunAndFinishes() async throws {
        let h = try harness(cap: 2)
        var ids: [String] = []
        for n in 0..<5 {
            ids.append(await h.gmail.deliver(payload: MislabeledFixture.payload(messageID: "<agenda-\(n)@example.net>")).messageID)
        }
        try await h.syncer.sync(reason: "launch")
        for id in ids { try await storeAsBefore(h, id, body: true) }
        for expected in [2, 2, 1, 0] {
            await h.gmail.resetAccounting()
            try await h.syncer.sync(reason: "poll")
            #expect(await getMessageCalls(h) == expected)
        }
        #expect(try ids.allSatisfy { try text(h, $0) == MislabeledFixture.words })
    }

    @Test func aFailedDownloadIsTriedAgainNextRun() async throws {
        let h = try harness()
        var ids: [String] = []
        for n in 0..<2 {
            ids.append(await h.gmail.deliver(payload: MislabeledFixture.payload(messageID: "<retry-\(n)@example.net>")).messageID)
        }
        try await h.syncer.sync(reason: "launch")
        for id in ids { try await storeAsBefore(h, id, body: true) }
        await h.gmail.resetAccounting()
        await h.gmail.failNext(.getMessage, with: .server(status: 503, message: nil))
        try await h.syncer.sync(reason: "poll")
        #expect(try ids.filter { try text(h, $0) == MislabeledFixture.words }.count == 1)

        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await getMessageCalls(h) == 1, "only the one that failed")
        #expect(try ids.allSatisfy { try text(h, $0) == MislabeledFixture.words })
        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await getMessageCalls(h) == 0)
    }

    @Test func aZeroCapMakesNoRequest() async throws {
        let h = try harness(cap: 0)
        let (id, _) = await h.gmail.deliver(payload: MislabeledFixture.payload())
        try await h.syncer.sync(reason: "launch")
        try await storeAsBefore(h, id, body: true)
        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await getMessageCalls(h) == 0)
        #expect(try text(h, id) == MislabeledFixture.asStoredBefore(MislabeledFixture.words))
    }
}
