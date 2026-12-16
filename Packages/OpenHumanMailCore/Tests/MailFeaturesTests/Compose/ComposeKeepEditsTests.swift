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
        let stored = try #require(await f.draftRow(old)).fields.attachments
        #expect(stored.count == 2 && stored.allSatisfy { $0.localPath?.contains("/\(old.rawValue)/") == true })
        let pastedBytes = try #require(bytes(f, try #require(stored.first { $0.isInline })))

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
}
