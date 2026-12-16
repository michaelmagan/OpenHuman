import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// Messages whose HTML body Gmail sends by attachment ID alone, with no inline data, as it may for large parts
enum AttachmentBodyFixture {
    static let attachmentID = "ATT-body-html"
    static let html = "<html><body><p>The full itinerary, with every stop.</p></body></html>"
    static let text = "The full itinerary."

    private static func h(_ n: String, _ v: String) -> GmailHeader { GmailHeader(name: n, value: v) }

    private static let top = [h("From", "Sam Rivera <sam@example.net>"), h("To", "me@example.com"), h("Subject", "Itinerary"),
                              h("Date", "Mon, 12 Oct 2026 09:00:00 +0000"), h("Message-ID", "<itinerary@example.net>"),
                              h("MIME-Version", "1.0")]

    private static func htmlPart(_ id: String, headers: [GmailHeader] = []) -> GmailMessagePart {
        GmailMessagePart(partId: id, mimeType: "text/html", filename: "",
                         headers: headers + [h("Content-Type", "text/html; charset=\"UTF-8\"")],
                         body: GmailMessagePartBody(attachmentId: attachmentID, size: html.utf8.count))
    }

    // A plain-text version inline and the HTML version by attachment ID
    static func alternative() -> GmailMessagePart {
        let plain = GmailMessagePart(partId: "0", mimeType: "text/plain", filename: "",
                                     headers: [h("Content-Type", "text/plain; charset=\"UTF-8\"")],
                                     body: GmailMessagePartBody(size: text.utf8.count, data: Base64URL.encode(Data(text.utf8))))
        return GmailMessagePart(partId: "", mimeType: "multipart/alternative", filename: "",
                                headers: top + [h("Content-Type", "multipart/alternative; boundary=\"alt\"")],
                                body: GmailMessagePartBody(size: 0), parts: [plain, htmlPart("1")])
    }

    // The HTML version alone, by attachment ID
    static func htmlOnly() -> GmailMessagePart {
        htmlPart("", headers: top)
    }

    static var served: [String: Data] { [attachmentID: Data(html.utf8)] }
}

@Suite struct BodyPartFetchTests {
    private func body(_ h: SyncHarness, _ id: String) throws -> MessageBody? {
        let message = try #require(try h.message(id))
        return try h.store.body(message.id)
    }

    @Test func aBodyGmailSentAsAnAttachmentIsShown() async throws {
        let h = try SyncHarness()
        try await h.syncer.sync(reason: "launch")
        await h.gmail.resetAccounting()
        let (id, _) = await h.gmail.deliver(payload: AttachmentBodyFixture.alternative(),
                                            attachments: AttachmentBodyFixture.served)
        try await h.syncer.sync(reason: "poll")

        let stored = try #require(try body(h, id))
        #expect(stored.html == AttachmentBodyFixture.html)
        #expect(stored.text == AttachmentBodyFixture.text)
        #expect(!stored.decodeWarnings.contains("body part stored as an attachment"))
        let message = try #require(try h.message(id))
        #expect(message.bodyState == .stored)
        #expect(message.attachments.isEmpty, "the part is the body, not a file")
        #expect(await h.gmail.callCount(.getAttachment) == 1)
    }

    @Test func aBodyOpenedLaterIsCompletedToo() async throws {
        let h = try SyncHarness(settings: SyncSettings(prefetchFullBodies: 0))
        let (id, _) = await h.gmail.deliver(payload: AttachmentBodyFixture.htmlOnly(), attachments: AttachmentBodyFixture.served)
        try await h.syncer.sync(reason: "launch")
        _ = try await BodyFetcher(account: h.account, store: h.store, api: h.gmail).ensureBody(GmailMessageID(id))

        let stored = try #require(try body(h, id))
        #expect(stored.html == AttachmentBodyFixture.html)
        #expect(try h.message(id)?.attachments.isEmpty == true)
    }

    @Test func aBodyPartThatFailsToDownloadIsListedAsAFile() async throws {
        let h = try SyncHarness(settings: SyncSettings(prefetchFullBodies: 0), onDisk: true)
        let directory = try #require(h.location?.directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await h.syncer.sync(reason: "launch")
        let (id, _) = await h.gmail.deliver(payload: AttachmentBodyFixture.htmlOnly(), attachments: AttachmentBodyFixture.served)
        await h.gmail.failNext(.getAttachment, with: .server(status: 503, message: nil))
        try await h.syncer.sync(reason: "poll")

        let message = try #require(try h.message(id))
        #expect(message.bodyState == .stored, "the message is stored even though its body part is not")
        let file = try #require(message.attachments.first)
        #expect(message.attachments.count == 1)
        #expect(file.filename == "body.html" && file.mimeType == "text/html" && !file.isInline)
        #expect(file.gmailAttachmentID == AttachmentBodyFixture.attachmentID)
        let stored = try #require(try body(h, id))
        #expect(stored.decodeWarnings.contains("body part stored as an attachment"))

        let fetcher = AttachmentFetcher(account: h.account, store: h.store, api: h.gmail, storeDirectory: directory)
        let url = try await fetcher.attachmentFile(message: GmailMessageID(id), attachment: file.id)
        #expect(try Data(contentsOf: url) == Data(AttachmentBodyFixture.html.utf8), "the file opens to the body")
    }

    @Test func theRepairCompletesAStoredBodyThatLeftOutAPart() async throws {
        let h = try SyncHarness(settings: SyncSettings(prefetchFullBodies: 0, inviteChecksPerRun: 0, bodyRepairsPerRun: 20,
                                                       bodyRepairInterval: .zero))
        let (id, _) = await h.gmail.deliver(payload: AttachmentBodyFixture.alternative(),
                                            attachments: AttachmentBodyFixture.served)
        try await h.syncer.sync(reason: "launch")
        // What an earlier parser stored: the plain text only, the HTML part dropped with a warning and listed nowhere
        let message = try await h.gmail.getMessage(id: id, format: .full, metadataHeaders: [], priority: .sync)
        var before = try GmailMapper.messageUpsert(message, includeBody: true)
        before.attachments = []
        _ = try h.store.upsertMessages([before], account: h.account, generation: try h.status().generation)
        let earlier = try #require(try body(h, id))
        #expect(earlier.html == nil && earlier.text == AttachmentBodyFixture.text)

        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        let repaired = try #require(try body(h, id))
        #expect(repaired.html == AttachmentBodyFixture.html && repaired.text == AttachmentBodyFixture.text)
        #expect(try h.message(id)?.attachments.isEmpty == true)
        #expect(await h.gmail.callCount(.getMessage) == 1)
        #expect(await h.gmail.callCount(.getAttachment) == 1)

        await h.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await h.gmail.callCount(.getMessage) == 0, "the pass is done")
    }
}
