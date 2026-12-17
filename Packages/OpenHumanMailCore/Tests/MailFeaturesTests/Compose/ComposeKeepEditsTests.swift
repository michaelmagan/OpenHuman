import Foundation
import MailFakes
import MailModel
import MailRender
import OpenHumanCore
import Testing
@testable import MailFeatures

// When the stored draft is sent or deleted elsewhere while this window holds unsaved typing, the typing is kept as a
// new draft. That draft must be a whole copy: the quote once, and every file and picture in storage of its own.
@MainActor
@Suite(.serialized) struct ComposeKeepEditsTests {
    static let pdf = Data("%PDF-1.4 synthetic kept attachment".utf8)
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    static let gmailFile = DraftAttachmentInfo(filename: "from-gmail.pdf", mimeType: "application/pdf", size: 6)
    static let gmailPicture = DraftAttachmentInfo(filename: "logo.png", mimeType: "image/png", size: 8,
                                                  contentID: "logo@example.test", isInline: true)

    private func occurrences(_ needle: String, in text: String?) -> Int {
        (text ?? "").components(separatedBy: needle).count - 1
    }

    private func reply(_ f: ComposeFixture) async throws -> (ComposeSession, DraftKey) {
        f.compose.openDrafts = OpenDraftRegistry()
        await f.loaded()
        let thread = try #require(f.router.list?.cursor)
        let session = try #require(f.compose.openReply(thread, mode: .reply))
        await session.settle()
        let key = try #require(session.draftKey)
        #expect(QuoteSplit.quoteBlockCount(session.quotedHTML) == 1)
        return (session, key)
    }

    // Deleted elsewhere: the store drops the row and removes the draft's folder before this window saves again
    private func goneElsewhere(_ f: ComposeFixture, _ session: ComposeSession, _ key: DraftKey) async throws {
        session.stopObserving()
        try await f.store.discardDraft(key)
        try? FileManager.default.removeItem(at: f.stagingDirectory.url.appendingPathComponent(key.rawValue))
    }

    private func keptDraft(_ f: ComposeFixture, _ session: ComposeSession, leaving old: DraftKey) async throws -> DraftSummary {
        await soon { session.draftKey != nil && session.draftKey != old && session.saveState == .saved }
        await session.settle()
        let fresh = try #require(session.draftKey)
        return try #require(await f.draftRow(fresh))
    }

    // Closed and opened again from the list: the window knows only the Gmail message the draft answers
    private func reopened(_ f: ComposeFixture, _ first: ComposeSession, _ key: DraftKey) async throws -> ComposeSession {
        first.updateBody(doc("Started earlier"))
        await first.settle()
        f.compose.close(first)
        await f.compose.settle()
        f.compose.recovery.remove(key)
        let session = try #require(await f.compose.openDraft(key).value)
        await session.settle()
        #expect(session.replyTo == nil && session.replyToGmailMessageID != nil)
        return session
    }

    private func bytes(_ f: ComposeFixture, _ attachment: DraftAttachmentInfo) -> Data? {
        guard let path = attachment.localPath,
              let url = DirectoryAttachmentStaging(directory: f.stagingDirectory.url).fileURL(forLocalPath: path) else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    @Test func aReplyKeptAsANewDraftQuotesOnceAndKeepsItsFilesAndPastedPictures() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        let source = TemporaryDirectory("oh-keep-edits-source", isDirectory: true)
        try FileManager.default.createDirectory(at: source.url, withIntermediateDirectories: true)
        let file = source.url.appendingPathComponent("plan.pdf")
        try Self.pdf.write(to: file)

        session.attach([file])
        let picture = try #require(session.addInlineImage(data: Self.png, fileExtension: "png"))
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("First words", [])]), .image(picture)]))
        await session.settle()
        let storedRow = try #require(await f.draftRow(old))
        let stored = storedRow.fields.attachments
        #expect(stored.count == 2 && stored.allSatisfy { $0.localPath?.contains("/\(old.rawValue)/") == true })
        let storedPicture = try #require(stored.first { $0.isInline })
        let pastedBytes = try #require(bytes(f, storedPicture))

        try await goneElsewhere(f, session, old)
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("Second thoughts", [])]), .image(picture)]))
        let row = try await keptDraft(f, session, leaving: old)

        #expect(QuoteSplit.quoteBlockCount(row.fields.bodyHTML) == 1, "the quote is not added a second time")
        #expect(occurrences("wrote:", in: row.fields.bodyText) == 1)
        #expect(row.fields.bodyHTML.contains("Second thoughts") && row.fields.bodyHTML.contains("cid:\(picture.contentID)"))
        #expect(row.fields.attachments.count == 2)
        #expect(row.fields.attachments.allSatisfy { !($0.localPath ?? "").contains("/\(old.rawValue)/") },
                "nothing points into the deleted folder")
        let kept = try #require(row.fields.attachments.first { !$0.isInline })
        #expect(kept.filename == "plan.pdf" && bytes(f, kept) == Self.pdf)
        let keptPicture = try #require(row.fields.attachments.first { $0.isInline })
        #expect(keptPicture.contentID == picture.contentID && bytes(f, keptPicture) == pastedBytes)
        #expect(session.notice?.kind == .info)
    }

    @Test func gmailOnlyPartsAreCopiedWhileTheOldDraftCanStillBeRead() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        f.store.setRemoteDraftAttachments(old, [
            RemoteDraftAttachment(attachment: Self.gmailFile, data: Data("gmail!".utf8)),
            RemoteDraftAttachment(attachment: Self.gmailPicture, data: Self.png),
        ])
        session.attachments += [Self.gmailFile, Self.gmailPicture]
        let picture = InlineImageRef(contentID: "logo@example.test", alt: "Logo")
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("First words", [])]), .image(picture)]))
        await session.settle()

        // The Gmail copy goes away with the draft; only what was read while it existed is left
        f.store.setRemoteDraftAttachments(old, [])
        try await goneElsewhere(f, session, old)
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("Second thoughts", [])]), .image(picture)]))
        let row = try await keptDraft(f, session, leaving: old)

        #expect(row.fields.attachments.count == 2)
        #expect(row.fields.attachments.allSatisfy { $0.localPath != nil }, "no part depends on the old Gmail draft")
        let file = try #require(row.fields.attachments.first { $0.filename == "from-gmail.pdf" })
        #expect(bytes(f, file) == Data("gmail!".utf8))
        let logo = try #require(row.fields.attachments.first { $0.isInline })
        #expect(logo.contentID == "logo@example.test" && bytes(f, logo) == Self.png)
        #expect(session.notice?.kind == .info)
    }

    // Two files of the same name from a draft written elsewhere: each keeps its own bytes by its Gmail part
    @Test func sameNamedGmailPartsAreCopiedByTheirPart() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        let one = DraftAttachmentInfo(filename: "scan.pdf", mimeType: "application/pdf", size: 4,
                                      remotePartID: "1", remoteMessageID: "m-old")
        let two = DraftAttachmentInfo(filename: "scan.pdf", mimeType: "application/pdf", size: 4,
                                      remotePartID: "2", remoteMessageID: "m-old")
        // Gmail lists the parts in another order than the window shows them
        f.store.setRemoteDraftAttachments(old, [
            RemoteDraftAttachment(attachment: two, data: Data("two!".utf8)),
            RemoteDraftAttachment(attachment: one, data: Data("one!".utf8)),
        ])
        session.attachments += [one, two]
        session.updateBody(doc("First words"))
        await session.settle()

        f.store.setRemoteDraftAttachments(old, [])
        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        let row = try await keptDraft(f, session, leaving: old)

        let kept = row.fields.attachments
        #expect(kept.count == 2)
        #expect(kept.allSatisfy { $0.localPath != nil }, "no part depends on the old Gmail draft")
        let keptOne = try #require(kept.first { $0.remotePartID == "1" })
        let keptTwo = try #require(kept.first { $0.remotePartID == "2" })
        #expect(bytes(f, keptOne) == Data("one!".utf8))
        #expect(bytes(f, keptTwo) == Data("two!".utf8))
        #expect(session.notice?.kind == .info)
    }

    @Test func partsThatCantBeCopiedAreDroppedAndNamed() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        let ghost = DraftAttachmentInfo(localPath: "Drafts/\(old.rawValue)/ghost.pdf", filename: "ghost.pdf",
                                        mimeType: "application/pdf", size: 3)
        session.attachments += [ghost, Self.gmailFile]
        session.updateBody(doc("First words"))
        await session.settle()

        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        let row = try await keptDraft(f, session, leaving: old)

        #expect(row.fields.attachments.isEmpty, "a chip that could never be sent is not kept")
        #expect(session.attachments.isEmpty)
        let notice = try #require(session.notice)
        #expect(notice.kind == .error)
        #expect(notice.text.contains("ghost.pdf") && notice.text.contains("from-gmail.pdf"),
                "the user is told which attachments are missing")
        #expect(QuoteSplit.quoteBlockCount(row.fields.bodyHTML) == 1)
    }

    @Test func aSendDuringWhichTheTextIsKeptAsANewDraftStopsUntilPressedAgain() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        session.updateBody(doc("First words"))
        await session.settle()

        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        #expect(await f.run(.send, in: session))
        #expect(!f.recorder.calls.contains("send"), "what was pressed was the old draft; the kept one is shown first")
        #expect(session.isOpen && session.notice?.kind == .info)
        let fresh = try #require(session.draftKey)
        #expect(fresh != old)

        #expect(await f.run(.send, in: session), "the next press sends the kept draft")
        #expect(f.recorder.calls.contains("send") && f.compose.heldSendCount == 1)
    }

    @Test func aSendThatLosesAnAttachmentWhileKeepingStopsAndNamesIt() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        session.attachments += [Self.gmailFile]
        session.updateBody(doc("First words"))
        await session.settle()

        // Gone elsewhere before the composer heard of it; the Gmail-only part can no longer be read
        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        #expect(await f.run(.send, in: session))
        #expect(!f.recorder.calls.contains("send"), "a file the user attached is never left out silently")
        #expect(session.isOpen && session.attachments.isEmpty)
        let notice = try #require(session.notice)
        #expect(notice.kind == .error && notice.text.contains("from-gmail.pdf"))

        #expect(await f.run(.send, in: session), "seen and pressed again: it goes without the file")
        #expect(f.recorder.calls.contains("send"))
    }

    @Test func theMissingAttachmentsNoticeStopsTheFirstSend() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        session.attachments += [Self.gmailFile]
        session.updateBody(doc("First words"))
        await session.settle()

        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        _ = try await keptDraft(f, session, leaving: old)
        #expect(session.notice?.kind == .error)

        #expect(await f.run(.send, in: session))
        #expect(!f.recorder.calls.contains("send"), "the first press names what is missing instead of sending")
        #expect(session.isOpen && session.notice?.text.contains("from-gmail.pdf") == true)
        #expect(await f.run(.send, in: session))
        #expect(f.recorder.calls.contains("send"))
    }

    @Test func aResumedReplyKeptAsANewDraftStillThreads() async throws {
        let f = ComposeFixture()
        let (first, old) = try await reply(f)
        let original = try #require(first.replyToGmailMessageID)
        let thread = try #require(await f.draftRow(old)?.thread)
        let session = try await reopened(f, first, old)
        session.updateBody(doc("More words"))
        await session.settle()

        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        let row = try await keptDraft(f, session, leaving: old)
        #expect(row.mode == .reply && row.replyToGmailMessageID == original, "the kept reply still answers the message")
        #expect(row.thread == thread, "and stays in the conversation")
        #expect(QuoteSplit.quoteBlockCount(row.fields.bodyHTML) == 1)
    }

    @Test func aResumedForwardKeptAsANewDraftKeepsTheOriginalsFiles() async throws {
        let f = ComposeFixture()
        f.compose.openDrafts = OpenDraftRegistry()
        await f.loaded()
        let thread = try #require(f.router.list?.cursor)
        let first = try #require(f.compose.openReply(thread, mode: .forward))
        await first.settle()
        let old = try #require(first.draftKey)
        let original = try #require(first.replyToGmailMessageID)
        let forwarded = DraftAttachmentInfo(sourceAttachmentID: 7, filename: "report.pdf", mimeType: "application/pdf",
                                            size: 20)
        first.attachments += [forwarded]
        let session = try await reopened(f, first, old)
        session.updateBody(doc("More words"))
        await session.settle()

        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        let row = try await keptDraft(f, session, leaving: old)
        #expect(row.mode == .forward && row.replyToGmailMessageID == original,
                "the kept forward can still fetch the original's files")
        #expect(row.fields.attachments == [forwarded])
    }

    @Test func aKeptReplyWhoseConversationWasDeletedForeverIsStillSavedAndSendable() async throws {
        let f = ComposeFixture()
        let (first, old) = try await reply(f)
        let thread = try #require(await f.draftRow(old)?.thread)
        let session = try await reopened(f, first, old)
        session.updateBody(doc("More words"))
        await session.settle()

        // Deleted forever elsewhere: the original goes with the conversation, and its drafts with it
        session.stopObserving()
        f.store.removeThreads([thread])
        try? FileManager.default.removeItem(at: f.stagingDirectory.url.appendingPathComponent(old.rawValue))
        session.updateBody(doc("Second thoughts"))
        let row = try await keptDraft(f, session, leaving: old)
        #expect(row.fields.bodyHTML.contains("Second thoughts"), "the text is stored, only without its thread")
        #expect(row.thread == nil && QuoteSplit.quoteBlockCount(row.fields.bodyHTML) == 1)

        #expect(await f.run(.send, in: session))
        #expect(f.recorder.calls.contains("send") && f.compose.heldSendCount == 1)
    }

    @Test func dropsAreCountedPerFileSoOneOfTwoSameNamedPartsStillStops() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        let source = TemporaryDirectory("oh-keep-edits-same-name", isDirectory: true)
        try FileManager.default.createDirectory(at: source.url, withIntermediateDirectories: true)
        let file = source.url.appendingPathComponent("from-gmail.pdf")
        try Self.pdf.write(to: file)
        session.attach([file])
        session.attachments += [Self.gmailFile]
        session.updateBody(doc("First words"))
        await session.settle()

        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        #expect(await f.run(.send, in: session))
        #expect(!f.recorder.calls.contains("send"), "the kept file has the same name, but the dropped one is still missing")
        #expect(session.attachments.map(\.filename) == ["from-gmail.pdf"])
        #expect(session.notice?.text.contains("from-gmail.pdf") == true)
    }

    // Kept as a new draft, but the new draft can't be stored: its text waits on disk under the window's own id
    private func keptButNotStored(_ f: ComposeFixture) async throws -> ComposeSession {
        let (session, old) = try await reply(f)
        session.updateBody(doc("First words"))
        await session.settle()

        f.recorder.failCreates(with: .unavailable("offline"))
        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        await soon { if case .failed = session.saveState { true } else { false } }
        await session.settle()
        #expect(session.draftKey == nil)
        return session
    }

    @Test func keptTextThatWasNeverStoredIsADraftAfterACrash() async throws {
        let dir = TemporaryDirectory("oh-kept-text-crash", isDirectory: true)
        let f = ComposeFixture()
        f.compose.recovery = FileDraftRecovery(directory: dir.url)
        let session = try await keptButNotStored(f)
        let disk = FileDraftRecovery(directory: dir.url)
        let records = disk.keptRecords()
        #expect(records.count == 1)
        #expect(records.first?.draftID == session.id.uuidString)
        #expect(records.first?.document == doc("Second thoughts"))
        #expect(DraftFolderClaims.shared.claimed.contains(session.id.uuidString), "the sweep leaves the window's folder alone")

        // The app is killed here: the window never closes. The next launch has the same store and drafts folder
        let env2 = AppEnvironment(data: f.store, commands: f.store, accounts: f.store, settings: f.store, isFake: true)
        env2.router.start()
        await eventually(timeout: .seconds(15)) { env2.router.active != nil }
        env2.compose.recovery = FileDraftRecovery(directory: dir.url)
        let claims = DraftFolderClaims()
        env2.compose.draftFolders = claims
        // What `restoreOpenDrafts` starts at launch
        let recovering = try #require(env2.compose.recoverKeptText())
        await recovering.value

        var rows: [DraftSummary] = []
        for try await list in f.store.drafts(ComposeFixture.work, review: false) {
            rows = list.filter { $0.fields.bodyHTML.contains("Second thoughts") }
            break
        }
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.mode == .reply && row.status == .editing)
        #expect(QuoteSplit.quoteBlockCount(row.fields.bodyHTML) == 1, "the quote it already held is not added again")
        disk.waitForPendingWrites()
        #expect(disk.keptRecords().isEmpty, "the record goes once its text is in a draft")
        #expect(claims.claimed.contains(session.id.uuidString), "its folder stays out of the sweep")
        let told = env2.notices.toasts.filter { $0.message.hasPrefix("Unsent text from last time was saved as a draft") }
        #expect(told.count == 1)
        let opened = try #require(await env2.compose.openDraft(row.id).value)
        #expect(opened.document == doc("Second thoughts"), "it opens as it was typed")
        #expect(env2.compose.recoverKeptText() == nil, "nothing is left to store or announce again")
    }

    @Test func discardingKeptTextThatWasNeverStoredRemovesItsRecord() async throws {
        let dir = TemporaryDirectory("oh-kept-text-discard", isDirectory: true)
        let f = ComposeFixture()
        f.compose.recovery = FileDraftRecovery(directory: dir.url)
        let session = try await keptButNotStored(f)
        let disk = FileDraftRecovery(directory: dir.url)
        #expect(disk.keptRecords().count == 1)

        #expect(await f.run(.discardDraft, in: session))
        f.discardGate.release()
        await f.settled()
        #expect(disk.keptRecords().isEmpty, "discarded text is not stored as a draft at the next launch")
        #expect(!f.recorder.calls.contains("discardDraft"), "there was no stored draft to discard")
    }

    @Test func aKeepWhileTheWindowClosesKeepsTheMissingFilesSoTheSendFailsLoudly() async throws {
        let f = ComposeFixture()
        let (session, old) = try await reply(f)
        let ghost = DraftAttachmentInfo(localPath: "Drafts/\(old.rawValue)/ghost.pdf", filename: "ghost.pdf",
                                        mimeType: "application/pdf", size: 3)
        session.attachments += [ghost, Self.gmailFile]
        session.updateBody(doc("First words"))
        await session.settle()

        try await goneElsewhere(f, session, old)
        session.updateBody(doc("Second thoughts"))
        f.compose.close(session)
        await f.compose.settle()

        // No window shows a notice now, so nothing is dropped: a send from anywhere fails and names the files
        let fresh = try #require(session.draftKey)
        #expect(fresh != old)
        let row = try #require(await f.draftRow(fresh))
        #expect(row.fields.bodyHTML.contains("Second thoughts"))
        #expect(row.fields.attachments.map(\.filename).sorted() == ["from-gmail.pdf", "ghost.pdf"])
        #expect(row.fields.attachments.contains(Self.gmailFile), "the Gmail-only part keeps its reference")
    }
}
