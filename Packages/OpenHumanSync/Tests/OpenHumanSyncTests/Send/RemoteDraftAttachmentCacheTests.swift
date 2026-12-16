import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct RemoteDraftAttachmentCacheTests {
    private let file = FakeGmailAttachment(filename: "plan.pdf", mimeType: "application/pdf",
                                           data: Data("Synthetic PDF bytes".utf8))

    private func imported(_ h: WriteHarness) async throws -> DraftListItem {
        let (gmailDraftID, _) = await h.gmail.seedDraft(subject: "Written elsewhere", attachments: [file])
        try await h.syncer.refreshDrafts()
        let draft = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(gmailDraftID)))
        #expect(draft.content.attachments.allSatisfy { $0.localPath == nil && $0.sourceAttachmentID == nil })
        return draft
    }

    private func edit(_ h: WriteHarness, _ id: DraftID, subject: String) throws {
        var content = try h.draft(id).content
        content.subject = subject
        _ = try h.store.updateDraft(id, content: content, expectedVersion: nil)
    }

    private func cacheFolder(_ h: WriteHarness, _ id: DraftID) -> URL {
        h.store.location.draftsDirectory.appendingPathComponent(id.rawValue, isDirectory: true)
            .appendingPathComponent(DraftRemoteCache.folderName, isDirectory: true)
    }

    @Test func twoAttachmentsWithTheSameNameAndSizeEachSendTheirOwnBytes() async throws {
        let h = try await WriteHarness(onDisk: true)
        let first = FakeGmailAttachment(filename: "scan.pdf", mimeType: "application/pdf", data: Data("Synthetic scan one".utf8))
        let second = FakeGmailAttachment(filename: "scan.pdf", mimeType: "application/pdf", data: Data("Synthetic scan two".utf8))
        let (gmailDraftID, _) = await h.gmail.seedDraft(subject: "Two scans", attachments: [first, second])
        try await h.syncer.refreshDrafts()
        let draft = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(gmailDraftID)))
        #expect(draft.content.attachments.map(\.filename) == ["scan.pdf", "scan.pdf"])
        let context = DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        for build in ["from Gmail", "from the local copy"] {
            let built = try await context.message(for: draft)
            #expect(built.outgoing.attachments.map(\.data) == [first.data, second.data], "\(build)")
        }
    }

    @Test func repeatedAutosavesDoNotDownloadTheGmailDraftAttachmentAgain() async throws {
        let h = try await WriteHarness(onDisk: true)
        let drainer = h.drainer(api: try h.client)
        let draft = try await imported(h)
        await h.gmail.resetAccounting()

        try edit(h, draft.id, subject: "First edit")
        try await h.upload(draft.id, drainer: drainer)
        #expect(await h.gmail.callCount(.getDraft) == 1)
        #expect(await h.gmail.callCount(.getAttachment) == 1)
        #expect(await h.gmail.callCount(.updateDraft) == 1)
        #expect(FileManager.default.fileExists(atPath: cacheFolder(h, draft.id)
            .appendingPathComponent(DraftRemoteCache.manifestName).path))

        await h.gmail.resetAccounting()
        for subject in ["Second edit", "Third edit"] {
            try edit(h, draft.id, subject: subject)
            let saved = try await h.upload(draft.id, drainer: drainer)
            #expect(!saved.isDirty)
            let raw = try #require(h.uploads().last?.raw)
            #expect(raw.contains(subject) && raw.contains("plan.pdf"))
            #expect(raw.contains(file.data.base64EncodedString()), "the bytes came from the local copy")
        }
        #expect(await h.gmail.callCount(.getDraft) == 0, "no drafts.get of the draft just uploaded")
        #expect(await h.gmail.callCount(.getAttachment) == 0)
        #expect(await h.gmail.callCount(.getMessage) == 0)
        #expect(await h.gmail.callCount(.updateDraft) == 2)
    }

    // The cache is filled by a build rather than an upload: the fake stores uploaded drafts without their attachments
    @Test func aGmailCopyThatChangedOrConflictsIsReadAgain() async throws {
        let h = try await WriteHarness(onDisk: true)
        let draft = try await imported(h)
        let context = DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)

        await h.gmail.resetAccounting()
        _ = try await context.message(for: try h.draft(draft.id))
        #expect(await h.gmail.callCount(.getDraft) == 1, "the first build reads Gmail's copy")

        await h.gmail.resetAccounting()
        _ = try await context.message(for: try h.draft(draft.id))
        #expect(await h.gmail.callCount(.getDraft) == 0)

        var elsewhere = try h.draft(draft.id)
        elsewhere.gmailMessageID = GmailMessageID("changed-elsewhere")
        await h.gmail.resetAccounting()
        let rebuilt = try await context.message(for: elsewhere)
        #expect(await h.gmail.callCount(.getDraft) == 1, "the cache describes another Gmail message")
        #expect(String(decoding: try rebuilt.raw(forSend: false), as: UTF8.self)
            .contains(file.data.base64EncodedString()))

        var conflicted = try h.draft(draft.id)
        conflicted.hasRemoteConflict = true
        await h.gmail.resetAccounting()
        _ = try await context.message(for: conflicted)
        #expect(await h.gmail.callCount(.getDraft) == 1, "a remote conflict reads Gmail's copy")
    }

    @Test func discardingTheDraftRemovesTheCachedBytes() async throws {
        let h = try await WriteHarness(onDisk: true)
        let draft = try await imported(h)
        let context = DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        _ = try await context.message(for: try h.draft(draft.id))
        let folder = cacheFolder(h, draft.id)
        #expect(FileManager.default.fileExists(atPath: folder.path))

        _ = try h.store.discardDraft(draft.id)
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        // A build that was already running when the draft was discarded reads Gmail and must not leave bytes behind
        var running = try h.draft(draft.id)
        running.state = .editing
        running.gmailMessageID = GmailMessageID("changed-elsewhere")
        await h.gmail.resetAccounting()
        _ = try await context.message(for: running)
        #expect(await h.gmail.callCount(.getDraft) == 1)
        #expect(!FileManager.default.fileExists(atPath: folder.path), "a discarded draft keeps no attachment bytes")
    }

    @Test func entriesAreValidOnlyForTheirGmailMessage() throws {
        let temporary = TemporaryDirectory("oh-remote-cache")
        let cache = try #require(DraftRemoteCache(draftsDirectory: temporary.url, draft: DraftID("ABC-123")))
        let key = DraftRemoteCache.Key(filename: "plan.pdf", mimeType: "Application/PDF", contentID: nil,
                                       isInline: false, position: 0)
        let other = DraftRemoteCache.Key(filename: "logo.png", mimeType: "image/png", contentID: "logo",
                                         isInline: true, position: 0)
        cache.begin(messageID: "m1")
        cache.save(Data("one".utf8), for: key, messageID: "m1")
        cache.save(Data("ignored".utf8), for: other, messageID: "m0")
        #expect(cache.data(for: [key], messageID: "m1") == [key: Data("one".utf8)])
        #expect(cache.data(for: [key, other], messageID: "m1") == nil, "every key must be present")
        #expect(cache.data(for: [key], messageID: "m2") == nil)

        cache.restamp(from: "m0", to: "m2", keeping: [key])
        #expect(cache.data(for: [key], messageID: "m2") == nil, "only the source message is restamped")
        cache.restamp(from: "m1", to: "m2", keeping: [key])
        #expect(cache.data(for: [key], messageID: "m2") == [key: Data("one".utf8)])
        #expect(cache.data(for: [key], messageID: "m1") == nil)

        cache.begin(messageID: "m3")
        #expect(cache.manifest()?.entries.isEmpty == true, "a new message drops the old bytes")
        let names = try FileManager.default.contentsOfDirectory(atPath: cache.folder.path)
        #expect(names == [DraftRemoteCache.manifestName])

        #expect(DraftRemoteCache(draftsDirectory: temporary.url, draft: DraftID("../escape")) == nil)
        #expect(DraftRemoteCache(draftsDirectory: temporary.url, draft: DraftID("")) == nil)
    }
}
