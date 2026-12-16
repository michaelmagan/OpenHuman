import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Synchronization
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

    @Test func aBodyPartGmailWillNotServeIsListedAsAFile() async throws {
        // Why: no invite check or repair in the same run, which would download the message again before the checks
        let quiet = SyncSettings(prefetchFullBodies: 0, inviteChecksPerRun: 0, bodyRepairsPerRun: 0)
        let h = try SyncHarness(settings: quiet, onDisk: true)
        let directory = try #require(h.location?.directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await h.syncer.sync(reason: "launch")
        let (id, _) = await h.gmail.deliver(payload: AttachmentBodyFixture.htmlOnly(), attachments: AttachmentBodyFixture.served)
        await h.gmail.failNext(.getAttachment, with: .notFound("attachment"))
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

    @Test func aBodyPartThatMayDownloadLaterLeavesTheMessageToBeFetchedAgain() async throws {
        let quiet = SyncSettings(prefetchFullBodies: 0, inviteChecksPerRun: 0, bodyRepairsPerRun: 0)
        let h = try SyncHarness(settings: quiet, recording: true)
        let recorder = try #require(h.recorder)
        try await h.syncer.sync(reason: "launch")
        #expect(await h.syncer.runBackfill() == .complete)
        let (id, _) = await h.gmail.deliver(payload: AttachmentBodyFixture.htmlOnly(), attachments: AttachmentBodyFixture.served)
        recorder.reset()
        await h.gmail.failNext(.getAttachment, with: .transport(.timedOut))
        try await h.syncer.sync(reason: "poll")

        let deferred = try #require(try h.message(id))
        #expect(deferred.bodyState != .stored, "no body is stored in place of the part")
        #expect(deferred.attachments.isEmpty)
        #expect(recorder.calls(.getAttachment).map(\.priority) == [.sync])

        await h.gmail.failNext(.getAttachment, with: .rateLimited(retryAfter: nil))
        let fetcher = BodyFetcher(account: h.account, store: h.store, api: h.gmail)
        await #expect(throws: GmailError.rateLimited(retryAfter: nil)) {
            _ = try await fetcher.ensureBody(GmailMessageID(id))
        }
        #expect(try h.message(id)?.bodyState != .stored, "opening it shows the failure, not a file")

        recorder.reset()
        #expect(await h.syncer.runBackfill() == .complete)
        let stored = try #require(try body(h, id))
        #expect(stored.html == AttachmentBodyFixture.html)
        #expect(!stored.decodeWarnings.contains("body part stored as an attachment"))
        let message = try #require(try h.message(id))
        #expect(message.bodyState == .stored && message.attachments.isEmpty)
        #expect(recorder.calls(.getAttachment).map(\.priority) == [.backfill])
    }

    @Test func aBodyDeferredWhileABackfillRunsIsFetchedByTheNextOne() async throws {
        let policy = Mutex(BodyDownloadPolicy(enabled: false))
        let clock = InstantClock(now: testNow)
        let settings = SyncSettings(prefetchFullBodies: 0, bodyHorizon: .seconds(86_400), inviteChecksPerRun: 0,
                                    bodyRepairsPerRun: 0)
        let h = try SyncHarness(settings: settings, clock: clock, recording: true)
        let recorder = try #require(h.recorder)
        _ = await h.gmail.seedMailbox(count: 60, end: testNow.addingTimeInterval(-3 * 86_400))
        try await h.syncer.sync(reason: "launch")
        let syncer = AccountSyncer(account: h.account, store: h.store, api: recorder, clock: clock, settings: settings,
                                   bodyPolicy: { policy.withLock { $0 } })
        #expect(await syncer.runBackfill() == .complete)
        let (id, _) = await h.gmail.deliver(payload: AttachmentBodyFixture.htmlOnly(),
                                            date: testNow.addingTimeInterval(-3_600),
                                            attachments: AttachmentBodyFixture.served)

        // While the deep pass waits on its first page, a poll defers the new message's body and the deep pass is
        // then switched off, so the pass ends without querying again
        let gmail = h.gmail
        let fired = Mutex(false)
        recorder.setHook { call, _ in
            guard call.method == .getMessage, call.priority == .backfill else { return }
            let first = fired.withLock { done in
                let was = done
                done = true
                return !was
            }
            guard first else { return }
            await gmail.failNext(.getAttachment, with: .transport(.timedOut))
            _ = try? await syncer.sync(reason: "poll")
            policy.withLock { $0 = BodyDownloadPolicy(enabled: false) }
        }
        policy.withLock { $0 = BodyDownloadPolicy() }
        await syncer.bodySettingsChanged()
        #expect(await syncer.runBackfill() == .complete)
        #expect(fired.withLock { $0 }, "the poll ran inside the deep pass")
        #expect(try h.message(id)?.bodyState != .stored, "deferred by the poll")

        recorder.setHook(nil)
        recorder.reset()
        #expect(await syncer.runBackfill() == .complete, "the deferral leaves the backfill unfinished")
        let stored = try #require(try body(h, id))
        #expect(stored.html == AttachmentBodyFixture.html)
        #expect(try h.message(id)?.bodyState == .stored)
        #expect(recorder.calls(.getAttachment).map(\.priority) == [.backfill])
    }

    @Test func aDraftWhoseBodyPartMayDownloadLaterKeepsItsLocalCopy() async throws {
        let h = try SyncHarness()
        await h.gmail.seedInbox(count: 2)
        let remote = await h.gmail.seedDraft(subject: "Itinerary", body: "First version.")
        try await h.syncer.sync(reason: "launch")
        try await h.syncer.refreshDrafts()
        let before = try #require(try h.store.drafts(account: h.account, states: [.editing], limit: 10).first)
        #expect(before.gmailDraftID?.rawValue == remote.draftID)

        await h.gmail.replaceDraft(id: remote.draftID, payload: AttachmentBodyFixture.alternative(),
                                   attachments: AttachmentBodyFixture.served)
        await h.gmail.failNext(.getAttachment, with: .server(status: 503, message: nil))
        try await h.syncer.refreshDrafts()
        let kept = try #require(try h.store.draft(before.id))
        #expect(kept.state == .editing, "a draft that could not be read whole is not discarded")
        #expect(kept.gmailMessageID == before.gmailMessageID && kept.localVersion == before.localVersion,
                "the local copy is not replaced by one without the HTML version")
        #expect(kept.content.bodyText == before.content.bodyText && kept.content.bodyHTML == before.content.bodyHTML)

        try await h.syncer.refreshDrafts()
        let after = try #require(try h.store.draft(before.id))
        #expect(after.state == .editing && after.gmailMessageID != before.gmailMessageID)
        #expect(after.content.bodyHTML.contains("every stop"), "the next refresh reads the whole draft")
        #expect(after.content.attachments.isEmpty)
    }

    @Test func aDraftSkippedForABodyPartIsReadByALaterPollWithoutDraftHistory() async throws {
        let h = try SyncHarness(recording: true)
        let recorder = try #require(h.recorder)
        await h.gmail.seedInbox(count: 2)
        let remote = await h.gmail.seedDraft(subject: "Itinerary", body: "First version.")
        try await h.syncer.sync(reason: "launch")
        try await h.syncer.refreshDrafts()
        let before = try #require(try h.store.drafts(account: h.account, states: [.editing], limit: 10).first)

        // Every body part read for sync fails while `failing` is set
        let gmail = h.gmail
        let failing = Mutex(true)
        recorder.setHook { call, _ in
            guard call.method == .getAttachment, call.priority == .sync, failing.withLock({ $0 }) else { return }
            await gmail.failNext(.getAttachment, with: .server(status: 503, message: nil))
        }
        await h.gmail.replaceDraft(id: remote.draftID, payload: AttachmentBodyFixture.alternative(),
                                   attachments: AttachmentBodyFixture.served)
        // This poll reads the draft history, and the draft refresh it starts leaves the new version out
        try await h.syncer.sync(reason: "poll")
        let kept = try #require(try h.store.draft(before.id))
        #expect(kept.gmailMessageID == before.gmailMessageID, "the local copy stays while the part fails")
        let deferred = await h.syncer.draftsDeferred
        #expect(deferred)

        failing.withLock { $0 = false }
        try await h.syncer.sync(reason: "poll")
        let after = try #require(try h.store.draft(before.id))
        #expect(after.state == .editing && after.gmailMessageID != before.gmailMessageID,
                "a plain poll refreshes drafts while one is deferred")
        #expect(after.content.bodyHTML.contains("every stop"))
        let cleared = await h.syncer.draftsDeferred
        #expect(!cleared, "a refresh that reads every draft clears the flag")
        recorder.setHook(nil)
    }

    @Test func aDraftDoesNotSendABodyPartGmailSentAsAnAttachment() throws {
        let draft = GmailDraft(id: "d1", message: GmailMessage(id: "dm1", threadId: "t1",
                                                               payload: AttachmentBodyFixture.alternative()))
        let upsert = try GmailMapper.remoteDraft(draft)
        #expect(upsert.content.attachments.isEmpty, "the HTML version is never sent as a body.html file")
        #expect(upsert.content.bodyText == AttachmentBodyFixture.text)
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
