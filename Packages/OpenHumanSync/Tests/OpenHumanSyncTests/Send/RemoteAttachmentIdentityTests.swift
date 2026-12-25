import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// A draft written elsewhere with two files of the same name: removing the first here must send the second's bytes
@Suite struct RemoteAttachmentIdentityTests {
    // Same name, type and size: only Gmail's part tells them apart
    private let first = FakeGmailAttachment(filename: "scan.pdf", mimeType: "application/pdf",
                                            data: Data("Synthetic scan one".utf8))
    private let second = FakeGmailAttachment(filename: "scan.pdf", mimeType: "application/pdf",
                                             data: Data("Synthetic scan two".utf8))

    private func imported(_ h: WriteHarness, _ files: [FakeGmailAttachment]) async throws -> DraftListItem {
        let (gmailDraftID, _) = await h.gmail.seedDraft(subject: "Two scans", attachments: files)
        try await h.syncer.refreshDrafts()
        let draft = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(gmailDraftID)))
        #expect(draft.content.attachments.map(\.filename) == ["scan.pdf", "scan.pdf"])
        return draft
    }

    private func removeFirst(_ h: WriteHarness, _ id: DraftID) throws -> DraftListItem {
        var content = try h.draft(id).content
        content.attachments.removeFirst()
        _ = try h.store.updateDraft(id, content: content, expectedVersion: nil)
        return try h.draft(id)
    }

    @Test func importedAttachmentsKnowTheirGmailPart() async throws {
        let h = try await WriteHarness(onDisk: true)
        let draft = try await imported(h, [first, second])
        let parts = draft.content.attachments.map(\.remotePartID)
        #expect(parts.allSatisfy { $0 != nil })
        #expect(Set(parts).count == 2, "each file has its own part")
        let messages = Set(draft.content.attachments.map(\.remoteMessageID))
        #expect(messages == [draft.gmailMessageID?.rawValue])
    }

    @Test func removingTheFirstOfTwoSameNamedFilesSendsTheKeptFilesBytes() async throws {
        let h = try await WriteHarness(onDisk: true)
        let draft = try await imported(h, [first, second])
        let kept = try removeFirst(h, draft.id)
        #expect(kept.content.attachments.count == 1)

        let context = DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let built = try await context.message(for: kept)
        let data = built.outgoing.attachments.map(\.data)
        #expect(data == [second.data], "read from Gmail's copy, which still holds both")
    }

    @Test func removingTheFirstAfterBothWereCachedSendsTheKeptFilesBytes() async throws {
        let h = try await WriteHarness(onDisk: true)
        let draft = try await imported(h, [first, second])
        let context = DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let both = try await context.message(for: try h.draft(draft.id))
        let bothData = both.outgoing.attachments.map(\.data)
        #expect(bothData == [first.data, second.data])

        let kept = try removeFirst(h, draft.id)
        await h.gmail.resetAccounting()
        let built = try await context.message(for: kept)
        let data = built.outgoing.attachments.map(\.data)
        #expect(data == [second.data], "from the local copy of the kept file")
        let reads = await h.gmail.callCount(.getDraft)
        #expect(reads == 0, "the cached bytes are keyed by the part, not by the position")
    }

    @Test func theUploadAfterRemovingTheFirstCarriesOnlyTheKeptFile() async throws {
        let h = try await WriteHarness(onDisk: true)
        let drainer = h.drainer(api: try h.client)
        let draft = try await imported(h, [first, second])
        _ = try removeFirst(h, draft.id)
        try await h.upload(draft.id, drainer: drainer)
        let raw = try #require(h.uploads().last?.raw)
        #expect(raw.contains(second.data.base64EncodedString()))
        #expect(!raw.contains(first.data.base64EncodedString()), "the removed file is not uploaded")
    }

    // Gmail's copy is now one uploaded here, and the bytes saved with it are gone: the order is all that is left
    private func uploadedWithoutCache(_ h: WriteHarness) async throws -> (DraftListItem, DrainContext) {
        await h.gmail.setKeepsUploadedAttachments(true)
        let drainer = h.drainer(api: try h.client)
        let draft = try await imported(h, [first, second])
        let uploaded = try await h.upload(draft.id, drainer: drainer)
        #expect(uploaded.gmailMessageID != nil && uploaded.gmailMessageID != draft.gmailMessageID)
        #expect(uploaded.content.attachments.allSatisfy { $0.remoteMessageID == draft.gmailMessageID?.rawValue },
                "the files still name the parts of the message they came with")
        let context = DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let copy = try await context.gmailDraftParts(of: uploaded)
        #expect(copy?.messageID == uploaded.gmailMessageID?.rawValue)
        #expect(copy?.attachments.count == 2, "Gmail's copy holds both uploaded files")
        context.remoteCache(for: draft.id)?.clear()
        return (uploaded, context)
    }

    @Test func afterAnUploadTheRemovalOfASameNamedFileFailsRatherThanGuess() async throws {
        let h = try await WriteHarness(onDisk: true)
        let (uploaded, context) = try await uploadedWithoutCache(h)
        let kept = try removeFirst(h, uploaded.id)
        await #expect(throws: DraftMessage.Failure.self, "two equal candidates and one file: no bytes are guessed") {
            _ = try await context.message(for: kept)
        }
    }

    // The user removes the first Gmail file and attaches a file from disk with the same name and size
    @Test func afterAnUploadASameSizedLocalFileInPlaceOfARemovedOneFailsRatherThanGuess() async throws {
        let h = try await WriteHarness(onDisk: true)
        let (uploaded, context) = try await uploadedWithoutCache(h)
        let replacement = Data("Synthetic scan new".utf8)
        #expect(replacement.count == first.data.count)
        let folder = h.store.location.draftsDirectory.appendingPathComponent(uploaded.id.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try replacement.write(to: folder.appendingPathComponent("local-scan.pdf"))
        var content = try h.draft(uploaded.id).content
        content.attachments.removeFirst()
        content.attachments.append(DraftAttachment(localPath: "Drafts/\(uploaded.id.rawValue)/local-scan.pdf",
                                                   filename: "scan.pdf", mimeType: "application/pdf",
                                                   size: replacement.count, isInline: false))
        _ = try h.store.updateDraft(uploaded.id, content: content, expectedVersion: nil)
        let edited = try h.draft(uploaded.id)
        await #expect(throws: DraftMessage.Failure.self, "the kept Gmail file must not take the removed one's bytes") {
            _ = try await context.message(for: edited)
        }
    }

    // In Gmail on the web the first file was replaced by another of the same name and size while this row was dirty
    @Test func aGmailCopyChangedElsewhereFailsRatherThanGuess() async throws {
        let h = try await WriteHarness(onDisk: true)
        let (uploaded, context) = try await uploadedWithoutCache(h)
        let other = FakeGmailAttachment(filename: "scan.pdf", mimeType: "application/pdf",
                                        data: Data("Synthetic scan xyz".utf8))
        #expect(other.data.count == first.data.count)
        let (elsewhereDraftID, _) = await h.gmail.seedDraft(subject: "Two scans", attachments: [second, other])
        var conflicted = try h.draft(uploaded.id)
        conflicted.gmailDraftID = GmailDraftID(elsewhereDraftID)
        conflicted.hasRemoteConflict = true
        await #expect(throws: DraftMessage.Failure.self, "Gmail's copy is not the one uploaded here") {
            _ = try await context.message(for: conflicted)
        }
    }

    @Test func afterAnUploadUnchangedSameNamedFilesKeepTheirOrder() async throws {
        let h = try await WriteHarness(onDisk: true)
        let (uploaded, context) = try await uploadedWithoutCache(h)
        let built = try await context.message(for: try h.draft(uploaded.id))
        let data = built.outgoing.attachments.map(\.data)
        #expect(data == [first.data, second.data], "nothing was removed since the upload, so its order holds")
    }

    // A draft stored before attachments knew their Gmail part: files of different sizes are still told apart
    @Test func anAttachmentWithoutAPartIsMatchedBySize() async throws {
        let h = try await WriteHarness(onDisk: true)
        let small = FakeGmailAttachment(filename: "scan.pdf", mimeType: "application/pdf", data: Data("A".utf8))
        let large = FakeGmailAttachment(filename: "scan.pdf", mimeType: "application/pdf", data: Data("BB".utf8))
        let draft = try await imported(h, [small, large])
        var content = draft.content
        content.attachments = [content.attachments[1]]
        content.attachments[0].remotePartID = nil
        content.attachments[0].remoteMessageID = nil
        _ = try h.store.updateDraft(draft.id, content: content, expectedVersion: nil)

        let context = DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let built = try await context.message(for: try h.draft(draft.id))
        let data = built.outgoing.attachments.map(\.data)
        #expect(data == [large.data])
    }

    @Test func aKeptCopyReadsTheKeptFilesBytes() async throws {
        let h = try await EngineHarness()
        let (gmailDraftID, _) = await h.gmail.seedDraft(subject: "Two scans", attachments: [first, second])
        _ = try await AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock).refreshDrafts()
        let draft = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(gmailDraftID)))
        var content = draft.content
        content.attachments.removeFirst()
        _ = try h.store.updateDraft(draft.id, content: content, expectedVersion: nil)

        let parts = try await h.engine().draftRemoteAttachments(draft.id)
        let data = parts.map(\.data)
        #expect(data == [second.data])
    }
}
