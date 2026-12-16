import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanMIME
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct ComposeEngineTests {
    private func occurrences(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private func uploads(_ h: EngineHarness, _ draft: DraftID) throws -> [OperationItem] {
        try h.ops().filter { if case let .upsertDraft(id, _) = $0.payload { return id == draft } else { return false } }
    }

    private func conversation(_ h: EngineHarness) async throws -> (thread: String, newest: GmailMessageID) {
        let thread = h.threads[0]
        let reply = await h.gmail.deliver(from: "Carol Example <carol@example.com>",
                                          to: "me@example.com, dave@example.com", subject: "Re: Seeded thread 0",
                                          body: "Synthetic reply body.", threadID: thread)
        return (thread, GmailMessageID(reply.messageID))
    }

    @Test func newDraftReplyAllWritesTheQuoteOnceAndSavesKeepIt() async throws {
        let h = try await EngineHarness()
        let (thread, newest) = try await conversation(h)
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let created = try await engine.newDraft(account: h.account, mode: .replyAll, replyTo: newest, origin: .user)
        #expect(created.version == 1)
        let skeleton = try #require(created.skeleton)
        #expect(skeleton.gmailThreadID == thread)
        #expect(skeleton.subject == "Re: Seeded thread 0")
        #expect(skeleton.inReplyTo != nil)
        var draft = try #require(try h.store.draft(created.id))
        #expect(occurrences("data-oh-quote", in: draft.content.bodyHTML) == 1)
        #expect(draft.content.to.map(\.email) == ["carol@example.com"])
        #expect(draft.content.cc.map(\.email) == ["dave@example.com"])
        #expect(draft.thread?.gmailThreadID.rawValue == thread)
        #expect(draft.reviewState == .none)

        var content = draft.content
        content.bodyHTML = "<p>Thanks</p>" + skeleton.quotedHTML
        let v2 = try await engine.saveDraft(created.id, content: content, expectedVersion: 1)
        #expect(v2 == 2)
        draft = try #require(try h.store.draft(created.id))
        #expect(occurrences("data-oh-quote", in: draft.content.bodyHTML) == 1)
        await #expect(throws: StoreError.self) {
            try await engine.saveDraft(created.id, content: content, expectedVersion: 1)
        }
        await engine.stop()
    }

    @Test func theSkeletonPreviewIsWhatNewDraftStoresAndWritesNothing() async throws {
        let h = try await EngineHarness()
        let (_, newest) = try await conversation(h)
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let opsBefore = try h.ops().count
        let preview = try #require(try DraftSkeleton.content(store: h.store, account: h.account, mode: .replyAll,
                                                             replyTo: newest))
        #expect(try h.ops().count == opsBefore)
        #expect(try DraftSkeleton.content(store: h.store, account: h.account, mode: .new, replyTo: nil) == nil)
        let created = try await engine.newDraft(account: h.account, mode: .replyAll, replyTo: newest, origin: .user)
        let stored = try #require(try h.store.draft(created.id)).content
        #expect(preview.to == stored.to && preview.cc == stored.cc && preview.subject == stored.subject)
        #expect(preview.bodyHTML == stored.bodyHTML && occurrences("data-oh-quote", in: preview.bodyHTML) == 1)
        #expect(preview.cc.map(\.email) == ["dave@example.com"], "the user's own address is left out")
        await engine.stop()
    }

    @Test func aForwardCarriesTheOriginalFilesAndTheQuoteIntoTheSentMessage() async throws {
        let h = try await EngineHarness(onDisk: true)
        defer { h.cleanup() }
        let pdf = Data("%PDF-1.4 synthetic forwarded document".utf8)
        let delivered = await h.gmail.deliver(
            from: "Carol Example <carol@example.com>", subject: "Quarterly report", body: "Synthetic report body.",
            html: "<p>Synthetic report body.</p><img src=\"cid:chart-1\">",
            attachments: [FakeGmailAttachment(filename: "report.pdf", mimeType: "application/pdf", data: pdf),
                          FakeGmailAttachment(filename: "chart.png", mimeType: "image/png", data: FakeGmailAttachment.tinyPNG,
                                              contentID: "chart-1")])
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let original = GmailMessageID(delivered.messageID)
        let initial = DraftContent(to: [EmailAddress(email: "dave@example.com")], cc: [], bcc: [], subject: "",
                                   bodyHTML: "", attachments: [])
        let created = try await engine.newDraft(account: h.account, mode: .forward, replyTo: original, origin: .user,
                                                initial: initial)
        let draft = try #require(try h.store.draft(created.id))
        let parts = try #require(try h.store.message(account: h.account, gmailMessageID: original)?.attachments)
        let file = try #require(parts.first { $0.filename == "report.pdf" })
        let chart = try #require(parts.first { $0.filename == "chart.png" })
        #expect(draft.content.subject == "Fwd: Quarterly report")
        #expect(Set(draft.content.attachments) == [
            DraftAttachment(sourceAttachmentID: file.id, filename: "report.pdf", mimeType: file.mimeType,
                            size: file.size, isInline: false),
            DraftAttachment(sourceAttachmentID: chart.id, filename: "chart.png", mimeType: chart.mimeType,
                            size: chart.size, contentID: "chart-1", isInline: true),
        ], "the file comes along, and the chart the quoted body shows goes as an inline part with its Content-ID")
        #expect(draft.content.bodyHTML.contains("cid:chart-1"))
        #expect(occurrences("data-oh-quote", in: draft.content.bodyHTML) == 1)
        #expect(draft.content.bodyHTML.contains("Forwarded message") && draft.content.bodyHTML.contains("Synthetic report body."))
        #expect(draft.content.bodyText?.contains("Synthetic report body.") == true)

        let preview = try #require(try DraftSkeleton.content(store: h.store, account: h.account, mode: .forward,
                                                             replyTo: original))
        #expect(preview.attachments == draft.content.attachments)
        let reply = try #require(try DraftSkeleton.content(store: h.store, account: h.account, mode: .reply,
                                                           replyTo: original))
        #expect(reply.attachments.isEmpty, "a reply leaves the files out")

        let outgoing = try await DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
            .message(for: draft)
        let raw = String(decoding: try outgoing.raw(forSend: true), as: UTF8.self)
        #expect(raw.contains("multipart/mixed") && raw.contains("report.pdf"))
        #expect(raw.contains(pdf.base64EncodedString()), "the file is fetched from the original message")
        #expect(raw.contains("multipart/related") && raw.contains("Content-ID: <chart-1>"),
                "the quoted cid: picture resolves to a part of the forward")
        #expect(raw.contains(String(FakeGmailAttachment.tinyPNG.base64EncodedString().prefix(60))))
        await engine.stop()
    }

    @Test func forwardedFilesLeaveOutPartsTheQuoteShowsAndAreAddedOnce() {
        let shown = AttachmentItem(id: 7, messageRowID: MessageRowID(rawValue: 1), partID: "1", filename: "logo.png",
                                   mimeType: "image/png", size: 10, contentID: "logo", isInline: true)
        let inlinePDF = AttachmentItem(id: 8, messageRowID: MessageRowID(rawValue: 1), partID: "2", filename: "plan.pdf",
                                       mimeType: "application/pdf", size: 20, isInline: true)
        let unshown = AttachmentItem(id: 9, messageRowID: MessageRowID(rawValue: 1), partID: "3", filename: "map.png",
                                     mimeType: "image/png", size: 30, contentID: "map", isInline: true)
        let files = DraftSkeleton.forwardedAttachments([shown, inlinePDF, unshown], html: "<img src=\"CID:logo\">")
        #expect(files.map(\.sourceAttachmentID) == [7, 8, 9])
        #expect(files[0] == DraftAttachment(sourceAttachmentID: 7, filename: "logo.png", mimeType: "image/png", size: 10,
                                            contentID: "logo", isInline: true), "a part the HTML shows stays inline")
        #expect(files.dropFirst().allSatisfy { !$0.isInline && $0.contentID == nil }, "every other part is a file")
        #expect(DraftSkeleton.forwardedAttachments([shown], html: nil) == [
            DraftAttachment(sourceAttachmentID: 7, filename: "logo.png", mimeType: "image/png", size: 10, isInline: false),
        ])

        let skeleton = ReplySkeleton(to: [], cc: [], subject: "Fwd: x", inReplyTo: nil, references: [],
                                     quotedHTML: ComposeSupport.quoteMarker + "q</div>", quotedText: "q", gmailThreadID: nil)
        let own = DraftAttachment(localPath: "Drafts/d/a.txt", filename: "a.txt", mimeType: "text/plain", size: 1,
                                  isInline: false)
        let initial = DraftContent(to: [], cc: [], bcc: [], subject: "", bodyHTML: "", attachments: [own, files[0]])
        let merged = ComposeSupport.merge(initial, skeleton, forwarded: files)
        #expect(merged.attachments == [own, files[0], files[1], files[2]])
        #expect(ComposeSupport.merge(nil, nil, forwarded: files).attachments.isEmpty)
    }

    @Test func forwardedInlinePartsMatchTheQuotedReferenceExactly() {
        func part(_ id: Int64, _ cid: String?) -> AttachmentItem {
            AttachmentItem(id: id, messageRowID: MessageRowID(rawValue: 1), partID: "\(id)", filename: "p\(id).png",
                           mimeType: "image/png", size: 1, contentID: cid, isInline: true)
        }
        let html = "<img src=\"cid:logo2\"><img src='cid:image001.png@01D9.ABC'><div style=\"background:url(cid:bg)\">"
        let out = DraftSkeleton.forwardedAttachments(
            [part(1, "logo"), part(2, "<image001.png@01D9.ABC>"), part(3, "bg"), part(4, "logo2"), part(5, "caf\u{E9}")],
            html: html + "<img src=\"cid:caf\u{E9}\">")
        #expect(out.map(\.isInline) == [false, true, true, true, false])
        #expect(out.map(\.contentID) == [nil, "image001.png@01D9.ABC", "bg", "logo2", nil],
                "a prefix match is not a reference; brackets are dropped; a Content-ID the builder refuses goes as a file")
    }

    @Test func forwardedPicturesMatchReferencesTheWayTheReaderDecodesThem() {
        func part(_ id: Int64, _ cid: String, inline: Bool) -> AttachmentItem {
            AttachmentItem(id: id, messageRowID: MessageRowID(rawValue: 1), partID: "\(id)", filename: "p\(id).png",
                           mimeType: "image/png", size: 1, contentID: cid, isInline: inline)
        }
        let html = "<img src=\"cid:a%40b\"><img src=\"cid:x&amp;y\"><img src=\"cid:%3Cbracketed%3E\">"
        let out = DraftSkeleton.forwardedAttachments(
            [part(1, "<a@b>", inline: false), part(2, "x&y", inline: true), part(3, "bracketed", inline: true),
             part(4, "unshown", inline: false)],
            html: html)
        #expect(out.map(\.isInline) == [true, true, true, false],
                "a percent-encoded or &amp; reference shows the part, whatever its disposition")
        #expect(out.map(\.contentID) == ["a@b", "x&y", "bracketed", nil])
    }

    @Test func aForwardedFileTheQuoteLinksToStaysAFileAndIsSent() async throws {
        let pdf = Data("%PDF-1.4 synthetic linked document".utf8)
        // `<object>` is cleaned out of the quote; `<a href>` stays in it. Either way the file keeps its chip
        for html in ["<p>Synthetic report body.</p><object data=\"cid:report@x\"></object>",
                     "<p>Synthetic report body. <a href=\"cid:report@x\">The report</a></p>"] {
            let h = try await EngineHarness(onDisk: true)
            defer { h.cleanup() }
            let delivered = await h.gmail.deliver(
                from: "Carol Example <carol@example.com>", subject: "Linked report", body: "Synthetic report body.",
                html: html,
                attachments: [FakeGmailAttachment(filename: "report.pdf", mimeType: "application/pdf", data: pdf,
                                                  contentID: "report@x", isAttachment: true)])
            let engine = h.engine()
            await engine.start()
            try await h.waitForSyncs(engine)
            let original = GmailMessageID(delivered.messageID)
            let part = try #require(try h.store.message(account: h.account, gmailMessageID: original)?.attachments.first)
            #expect(!part.isInline)
            let initial = DraftContent(to: [EmailAddress(email: "dave@example.com")], cc: [], bcc: [], subject: "",
                                       bodyHTML: "", attachments: [])
            let created = try await engine.newDraft(account: h.account, mode: .forward, replyTo: original, origin: .user,
                                                    initial: initial)
            let file = DraftAttachment(sourceAttachmentID: part.id, filename: "report.pdf", mimeType: part.mimeType,
                                       size: part.size, isInline: false)
            let createdDraft = try #require(try h.store.draft(created.id))
            #expect(createdDraft.content.attachments == [file],
                    "a file the sender attached is a file with a chip, not a hidden inline part")

            // The user types; the composer saves its text before the quote it shows
            let quote = try #require(created.skeleton).quotedHTML
            var edited = try #require(try h.store.draft(created.id)).content
            edited.bodyHTML = "<p>FYI</p>" + quote
            _ = try await engine.saveDraft(created.id, content: edited, expectedVersion: created.version)
            let draft = try #require(try h.store.draft(created.id))
            #expect(draft.content.attachments == [file])
            let outgoing = try await DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
                .message(for: draft)
            let raw = String(decoding: try outgoing.raw(forSend: true), as: UTF8.self)
            #expect(raw.contains("report.pdf") && raw.contains(pdf.base64EncodedString()), "the file is sent")
            #expect(!raw.contains("multipart/related"), "not as an inline part the recipient may not list")
            await engine.stop()
        }
    }

    @Test func aKeptForwardStillSendsTheOriginalsFiles() async throws {
        let h = try await EngineHarness(onDisk: true)
        defer { h.cleanup() }
        let pdf = Data("%PDF-1.4 synthetic kept forward".utf8)
        let delivered = await h.gmail.deliver(
            from: "Carol Example <carol@example.com>", subject: "Kept report", body: "Synthetic report body.",
            attachments: [FakeGmailAttachment(filename: "report.pdf", mimeType: "application/pdf", data: pdf)])
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let original = GmailMessageID(delivered.messageID)
        let initial = DraftContent(to: [EmailAddress(email: "dave@example.com")], cc: [], bcc: [], subject: "",
                                   bodyHTML: "", attachments: [])
        let first = try await engine.newDraft(account: h.account, mode: .forward, replyTo: original, origin: .user,
                                              initial: initial)
        // The composer's whole message, quote and forwarded file included, kept as a new draft of the same original
        let whole = try #require(try h.store.draft(first.id)).content
        #expect(whole.attachments.contains { $0.sourceAttachmentID != nil })
        let kept = try await engine.newDraft(account: h.account, mode: .forward, replyTo: original, origin: .user,
                                             initial: whole, carriesQuote: true)
        let draft = try #require(try h.store.draft(kept.id))
        #expect(draft.replyToMessageID == original, "the kept forward still knows where its files come from")
        #expect(draft.content.attachments == whole.attachments)
        let outgoing = try await DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
            .message(for: draft)
        let raw = String(decoding: try outgoing.raw(forSend: true), as: UTF8.self)
        #expect(raw.contains(pdf.base64EncodedString()), "the file is fetched from the original message")
        await engine.stop()
    }

    @Test func aKeptDraftThatAlreadyCarriesItsQuoteIsNotQuotedAgain() async throws {
        let h = try await EngineHarness()
        let (_, newest) = try await conversation(h)
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let first = try await engine.newDraft(account: h.account, mode: .reply, replyTo: newest, origin: .user)
        let quote = try #require(first.skeleton).quotedHTML
        let quoteText = try #require(first.skeleton).quotedText

        let whole = DraftContent(to: [], cc: [], bcc: [], subject: "Re: kept", bodyHTML: "<p>x</p>" + quote,
                                 bodyText: "x\n\n" + quoteText, attachments: [])
        let kept = try await engine.newDraft(account: h.account, mode: .reply, replyTo: newest, origin: .user,
                                             initial: whole, carriesQuote: true)
        let stored = try #require(try h.store.draft(kept.id))
        #expect(occurrences("data-oh-quote", in: stored.content.bodyHTML) == 1)
        #expect(stored.content.bodyHTML == whole.bodyHTML && stored.content.bodyText == whole.bodyText)
        #expect(stored.content.to.isEmpty && stored.content.subject == "Re: kept", "nothing is filled in from the original")
        #expect(stored.extraHeaders["In-Reply-To"] != nil, "the reply still threads")

        // Plain text has no HTML marker; the flag alone keeps the quote single
        let plain = DraftContent(to: [], cc: [], bcc: [], subject: "Re: kept", bodyHTML: "",
                                 bodyText: "x\n\n" + quoteText, attachments: [])
        let keptPlain = try await engine.newDraft(account: h.account, mode: .reply, replyTo: newest, origin: .user,
                                                  initial: plain, carriesQuote: true)
        let storedPlain = try #require(try h.store.draft(keptPlain.id)).content
        #expect(storedPlain.bodyHTML.isEmpty && storedPlain.bodyText == plain.bodyText)

        // Without the flag, content that already holds our quote marker is still not quoted twice
        let marked = try await engine.newDraft(account: h.account, mode: .reply, replyTo: newest, origin: .user,
                                               initial: whole)
        let markedContent = try #require(try h.store.draft(marked.id)).content
        #expect(occurrences("data-oh-quote", in: markedContent.bodyHTML) == 1)
        #expect(markedContent.to.map(\.email) == ["carol@example.com"], "recipients are still filled in")
        await engine.stop()
    }

    @Test func aKeptDraftWhoseOriginalWasDeletedForeverIsSavedWithoutThreadingAndSends() async throws {
        let h = try await EngineHarness()
        let (_, newest) = try await conversation(h)
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let first = try await engine.newDraft(account: h.account, mode: .reply, replyTo: newest, origin: .user)
        let quote = try #require(first.skeleton).quotedHTML

        // Deleted forever elsewhere: the original is gone from the store before the composer keeps its text
        _ = try h.store.deleteMessages([newest], account: h.account, historyID: HistoryID(1))
        #expect(try h.store.message(account: h.account, gmailMessageID: newest) == nil)
        let whole = DraftContent(to: [EmailAddress(email: "carol@example.com")], cc: [], bcc: [], subject: "Re: kept",
                                 bodyHTML: "<p>Kept words</p>" + quote, bodyText: "Kept words", attachments: [])
        let kept = try await engine.newDraft(account: h.account, mode: .reply, replyTo: newest, origin: .user,
                                             initial: whole, carriesQuote: true)
        let draft = try #require(try h.store.draft(kept.id))
        #expect(draft.content.bodyHTML == whole.bodyHTML, "the kept text is stored")
        #expect(draft.replyToMessageID == nil && draft.extraHeaders["In-Reply-To"] == nil, "only the threading is lost")
        let outgoing = try await DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
            .message(for: draft)
        let raw = String(decoding: try outgoing.raw(forSend: true), as: UTF8.self)
        #expect(raw.contains("Subject: Re: kept") && !raw.contains("In-Reply-To:"), "and it can be sent")

        // A new reply to a message that no longer exists still fails rather than losing its original silently
        await #expect(throws: (any Error).self) {
            _ = try await engine.newDraft(account: h.account, mode: .reply, replyTo: newest, origin: .user)
        }
        await engine.stop()
    }

    @Test func aDraftsGmailOnlyPartsAreReadForAKeptCopy() async throws {
        let h = try await EngineHarness()
        let file = FakeGmailAttachment(filename: "plan.pdf", mimeType: "application/pdf",
                                       data: Data("Synthetic PDF bytes".utf8))
        let sentElsewhere = await h.gmail.seedDraft(subject: "Sent elsewhere", attachments: [file])
        let deletedElsewhere = await h.gmail.seedDraft(subject: "Deleted elsewhere", attachments: [file])
        _ = try await AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock).refreshDrafts()
        let sent = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(sentElsewhere.draftID)))
        let deleted = try #require(try h.store.draft(account: h.account,
                                                     gmailDraftID: GmailDraftID(deletedElsewhere.draftID)))
        let engine = h.engine()

        let parts = try await engine.draftRemoteAttachments(sent.id)
        #expect(parts.map(\.attachment.filename) == ["plan.pdf"] && parts.first?.data == file.data)

        // Gmail web sends the draft: the draft is gone, the message it became still holds the file
        await h.gmail.setSendKeepsMessageID(true)
        _ = try await h.gmail.sendDraft(id: sentElsewhere.draftID)
        let remoteAttachments = try await engine.draftRemoteAttachments(sent.id)
        #expect(remoteAttachments.first?.data == file.data)

        // Deleted elsewhere: nothing holds the bytes, and the part says so rather than vanishing
        try await h.gmail.deleteDraft(id: deletedElsewhere.draftID)
        let gone = try await engine.draftRemoteAttachments(deleted.id)
        #expect(gone.map(\.attachment.filename) == ["plan.pdf"] && gone.first?.data == nil)
    }

    @Test func remoteSavesAreDebouncedFiveSecondsAndFlushedAtOnce() async throws {
        let h = try await EngineHarness()
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let created = try await engine.newDraft(account: h.account, mode: .new, replyTo: nil, origin: .user,
                                                initial: DraftContent(to: [EmailAddress(email: "bob@example.invalid")],
                                                                      cc: [], bcc: [], subject: "Hello", bodyHTML: "",
                                                                      attachments: []))
        #expect(try uploads(h, created.id).isEmpty)
        var content = try #require(try h.store.draft(created.id)).content
        content.bodyHTML = "<p>H</p>"
        _ = try await engine.saveDraft(created.id, content: content, expectedVersion: nil)
        content.bodyHTML = "<p>Hi</p>"
        _ = try await engine.saveDraft(created.id, content: content, expectedVersion: nil)
        #expect(try uploads(h, created.id).isEmpty)
        h.clock.advance(by: .seconds(5))
        try await eventually("one upload after 5 s") { try uploads(h, created.id).count == 1 }

        try await eventually("uploaded") { try uploads(h, created.id).first?.status == .succeeded }
        let draft = try #require(try h.store.draft(created.id))
        #expect(!draft.isDirty && draft.gmailDraftID != nil)

        let other = try await engine.newDraft(account: h.account, mode: .new, replyTo: nil, origin: .user)
        try await engine.flushDraft(other.id)
        #expect(try uploads(h, other.id).count == 1)
        await engine.stop()
    }

    @Test func aSaveWithUnchangedContentSchedulesNoUpload() async throws {
        let h = try await EngineHarness()
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let created = try await engine.newDraft(account: h.account, mode: .new, replyTo: nil, origin: .user,
                                                initial: DraftContent(to: [EmailAddress(email: "bob@example.invalid")],
                                                                      cc: [], bcc: [], subject: "Hello", bodyHTML: "",
                                                                      attachments: []))
        var content = try #require(try h.store.draft(created.id)).content
        content.bodyHTML = "<p>Hi</p>"
        #expect(try await engine.saveDraft(created.id, content: content, expectedVersion: nil) == 2)
        h.clock.advance(by: .seconds(5))
        try await eventually("uploaded") { try uploads(h, created.id).first?.status == .succeeded }

        let saved = try #require(try h.store.draft(created.id))
        #expect(!saved.isDirty)
        let debouncer = try #require(await engine.draftDebouncer)
        #expect(try await engine.saveDraft(created.id, content: saved.content, expectedVersion: nil) == saved.localVersion)
        #expect(try await engine.saveDraft(created.id, content: saved.content, expectedVersion: saved.localVersion)
                == saved.localVersion)
        #expect(await debouncer.pending.isEmpty, "an unchanged save starts no upload timer")
        #expect(try uploads(h, created.id).count == 1)
        #expect(try #require(try h.store.draft(created.id)).localVersion == saved.localVersion)
        await engine.stop()
    }

    @Test func flushingAnUnchangedDraftQueuesNoUpload() async throws {
        let h = try await EngineHarness()
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let created = try await engine.newDraft(account: h.account, mode: .new, replyTo: nil, origin: .user,
                                                initial: DraftContent(to: [EmailAddress(email: "bob@example.invalid")],
                                                                      cc: [], bcc: [], subject: "Hello", bodyHTML: "",
                                                                      attachments: []))
        try await engine.flushDraft(created.id)
        try await eventually("uploaded") { try uploads(h, created.id).first?.status == .succeeded }
        #expect(try !#require(try h.store.draft(created.id)).isDirty)

        try await engine.flushDraft(created.id)
        #expect(try uploads(h, created.id).count == 1, "closing the composer on an unchanged draft uploads nothing")
        await engine.stop()
    }

    @Test func aDiscardOrASendDropsThePendingUploadAndQuitOrStopQueuesTheRest() async throws {
        let h = try await EngineHarness()
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        func edited(_ subject: String) async throws -> DraftID {
            let created = try await engine.newDraft(
                account: h.account, mode: .new, replyTo: nil, origin: .user,
                initial: DraftContent(to: [EmailAddress(email: "bob@example.invalid")], cc: [], bcc: [], subject: subject,
                                      bodyHTML: "", attachments: []))
            var content = try #require(try h.store.draft(created.id)).content
            content.bodyHTML = "<p>Synthetic text.</p>"
            _ = try await engine.saveDraft(created.id, content: content, expectedVersion: nil)
            return created.id
        }
        let discarded = try await edited("Discarded"), sent = try await edited("Sent"), atQuit = try await edited("Quit")
        let debouncer = try #require(await engine.draftDebouncer)
        #expect(await debouncer.pending == [discarded, sent, atQuit])

        try await engine.discardDraft(discarded)
        let receipt = try await engine.send(sent, authorization: .userConfirmed, undoWindow: .seconds(600))
        #expect(receipt.upsertOperationID != nil)
        #expect(await debouncer.pending == [atQuit])
        #expect(try uploads(h, discarded).isEmpty)
        #expect(try uploads(h, sent).count == 1)
        #expect(try await engine.cancelSend(receipt))

        await engine.flushPendingSends(deadline: .seconds(20))
        #expect(try uploads(h, atQuit).count == 1)
        #expect(await debouncer.pending.isEmpty)

        let atStop = try await edited("Stop")
        await engine.stop()
        #expect(try uploads(h, atStop).count == 1)
        h.clock.advance(by: .seconds(5))
        #expect(try uploads(h, discarded).isEmpty && uploads(h, atQuit).count == 1)
    }

    @Test func aDraftEditedJustBeforeACrashIsUploadedAtTheNextLaunch() async throws {
        let h = try await EngineHarness()
        let first = h.engine()
        await first.start()
        try await h.waitForSyncs(first)
        let created = try await first.newDraft(account: h.account, mode: .new, replyTo: nil, origin: .user,
                                               initial: DraftContent(to: [EmailAddress(email: "bob@example.invalid")],
                                                                     cc: [], bcc: [], subject: "Before the crash",
                                                                     bodyHTML: "<p>First words.</p>", attachments: []))
        try await first.flushDraft(created.id)
        try await eventually("uploaded") { try uploads(h, created.id).first?.status == .succeeded }
        let gmailDraft = try #require(try h.store.draft(created.id)?.gmailDraftID)
        let untouched = try h.store.createDraft(account: h.account, mode: .new, replyTo: nil,
                                                content: DraftContent(to: [], cc: [], bcc: [], subject: "", bodyHTML: "",
                                                                      attachments: []),
                                                origin: .user, reviewState: .none, agentNote: nil, extraHeaders: [:])
        await first.stop()

        // The autosave reached SQLite, then the process died before the upload timer fired
        var content = try #require(try h.store.draft(created.id)).content
        content.bodyHTML = "<p>Typed just before the crash.</p>"
        _ = try h.store.updateDraft(created.id, content: content, expectedVersion: nil)
        #expect(try uploads(h, created.id).count == 1)

        let engine = h.engine()
        await engine.start()
        try await eventually("caught up") { try h.store.draft(created.id)?.isDirty == false }
        let saved = try #require(try h.store.draft(created.id))
        #expect(saved.gmailDraftID == gmailDraft)
        #expect(try uploads(h, created.id).count == 2)
        let message = try #require(saved.gmailMessageID)
        #expect(try await h.rawOnGmail(message.rawValue).contains("Typed just before the crash."))
        #expect(try uploads(h, untouched).isEmpty, "a composer never typed in is not uploaded")
        await engine.stop()
    }

    @Test func theLaunchCatchUpSkipsCleanConflictedQueuedAndAlreadyFailedDrafts() {
        let account = AccountID(rawValue: 1)
        let id = DraftID(rawValue: "synthetic-draft")
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        func draft(dirty: Bool = true, conflict: Bool = false, version: Int = 3, uploaded: Bool = true,
                   origin: DraftOrigin = .user) -> DraftListItem {
            DraftListItem(id: id, accountID: account, gmailDraftID: uploaded ? GmailDraftID("r-synthetic") : nil,
                          composeMode: .new,
                          content: DraftContent(to: [], cc: [], bcc: [], subject: "Synthetic", bodyHTML: "",
                                                attachments: []),
                          origin: origin, reviewState: .none, state: .editing, isDirty: dirty,
                          hasRemoteConflict: conflict, updatedAt: now, localVersion: version)
        }
        func upload(_ status: OperationStatus, version: Int) -> OperationItem {
            OperationItem(id: OperationID(rawValue: 7), accountID: account, kind: .upsertDraft,
                          payload: .upsertDraft(draftID: id, version: version), status: status, attempts: 1,
                          notBefore: now, nextRetryAt: now, origin: .app, createdAt: now, updatedAt: now)
        }
        #expect(MailEngine.needsCatchUpUpload(draft(), ops: []))
        #expect(MailEngine.needsCatchUpUpload(draft(version: 2, uploaded: false), ops: []))
        #expect(MailEngine.needsCatchUpUpload(draft(version: 1, uploaded: false, origin: .agent), ops: []))
        #expect(!MailEngine.needsCatchUpUpload(draft(version: 1, uploaded: false), ops: []))
        #expect(!MailEngine.needsCatchUpUpload(draft(dirty: false), ops: []))
        #expect(!MailEngine.needsCatchUpUpload(draft(conflict: true), ops: []))
        #expect(!MailEngine.needsCatchUpUpload(draft(), ops: [upload(.pending, version: 2)]))
        #expect(!MailEngine.needsCatchUpUpload(draft(), ops: [upload(.inFlight, version: 3)]))
        #expect(!MailEngine.needsCatchUpUpload(draft(), ops: [upload(.failed, version: 3)]))
        #expect(MailEngine.needsCatchUpUpload(draft(), ops: [upload(.failed, version: 2), upload(.succeeded, version: 2)]))
    }

    @Test func agentDraftsAreQueuedForReviewAndUpdatesKeepTheQuote() async throws {
        let h = try await EngineHarness()
        let (_, newest) = try await conversation(h)
        let app = h.engine()
        await app.start()
        try await h.waitForSyncs(app)
        try await app.ensureBodies(thread: try h.ref(h.threads[0]).rowID)
        let cli = h.engine(role: .localClient, factory: .some(nil))
        let first = DraftContent(to: [], cc: [], bcc: [], subject: "", bodyHTML: "<p>First pass</p>",
                                 bodyText: "First pass", attachments: [])
        let id = try await cli.createAgentDraft(account: h.account, mode: .reply, replyTo: newest, content: first,
                                                note: "drafted by an agent", origin: .cli)
        var draft = try #require(try h.store.draft(id))
        #expect(draft.origin == .cli && draft.reviewState == .pending)
        #expect(draft.agentNote == "drafted by an agent")
        #expect(draft.content.subject == "Re: Seeded thread 0")
        #expect(draft.content.bodyHTML.hasPrefix("<p>First pass</p>"))
        #expect(occurrences("data-oh-quote", in: draft.content.bodyHTML) == 1)
        let quote = try #require(draft.content.bodyHTML.range(of: ComposeSupport.quoteMarker)).lowerBound
        let quoteBlock = String(draft.content.bodyHTML[quote...])
        #expect(try uploads(h, id).count == 1)
        #expect(try uploads(h, id).first?.origin == .cli)

        var second = first
        second.bodyHTML = "<p>Second pass</p>"
        second.bodyText = "Second pass"
        try await cli.updateAgentDraft(id, content: second, note: nil)
        draft = try #require(try h.store.draft(id))
        #expect(draft.content.bodyHTML == "<p>Second pass</p>" + quoteBlock)
        #expect(draft.content.bodyText?.hasPrefix("Second pass\n\nOn ") == true)
        #expect(draft.content.subject == "Re: Seeded thread 0")
        #expect(draft.reviewState == .pending)

        try await app.setReviewState(id, .approved)
        #expect(try h.store.draft(id)?.reviewState == .approved)
        await app.stop()
    }

    @Test func composeHelpersOwnTheQuoteAndTheThreadingHeaders() {
        let skeleton = ReplySkeleton(to: [EmailAddress(email: "a@example.invalid")], cc: [], subject: "Re: x",
                                     inReplyTo: "<m2@example.invalid>",
                                     references: ["<m1@example.invalid>", "<m2@example.invalid>"],
                                     quotedHTML: ComposeSupport.quoteMarker + "<div class=\"gmail_attr\">On Mon, A &lt;a@example.invalid&gt; wrote:<br></div>q</div>",
                                     quotedText: "On Mon, A <a@example.invalid> wrote:\n> q", gmailThreadID: "t1")
        #expect(ComposeSupport.threadingHeaders(skeleton) == ["In-Reply-To": "<m2@example.invalid>",
                                                               "References": "<m1@example.invalid> <m2@example.invalid>"])
        #expect(ComposeSupport.threadingHeaders(nil).isEmpty)
        let initial = DraftContent(to: [EmailAddress(email: "b@example.invalid")], cc: [], bcc: [], subject: "",
                                   bodyHTML: "<p>hi</p>", bodyText: "hi", attachments: [])
        let merged = ComposeSupport.merge(initial, skeleton)
        #expect(merged.to.map(\.email) == ["b@example.invalid"])
        #expect(merged.subject == "Re: x")
        #expect(merged.bodyHTML == "<p>hi</p>" + skeleton.quotedHTML)
        #expect(merged.bodyText == "hi\n\n" + skeleton.quotedText)
        #expect(ComposeSupport.firstQuoteLine(skeleton.quotedHTML) == "On Mon, A <a@example.invalid> wrote:")

        var update = initial
        update.to = []
        update.bodyHTML = "<p>new</p>"
        update.bodyText = "new"
        let updated = ComposeSupport.agentUpdate(update, over: merged)
        #expect(updated.bodyHTML == "<p>new</p>" + skeleton.quotedHTML)
        #expect(updated.bodyText == "new\n\n" + skeleton.quotedText)
        #expect(updated.to == merged.to)
        let plain = ComposeSupport.agentUpdate(update, over: initial)
        #expect(plain.bodyHTML == "<p>new</p>")

        let file = DraftAttachment(sourceAttachmentID: 4, filename: "report.pdf", mimeType: "application/pdf", size: 9,
                                   isInline: false)
        let picture = DraftAttachment(sourceAttachmentID: 5, filename: "chart.png", mimeType: "image/png", size: 3,
                                      contentID: "chart-1", isInline: true)
        var withFiles = merged
        withFiles.attachments = [file, picture]
        #expect(ComposeSupport.agentUpdate(update, over: withFiles).attachments == [file, picture],
                "an update that sends no attachments keeps the draft's")
        var replacing = update
        replacing.attachments = [file]
        #expect(ComposeSupport.agentUpdate(replacing, over: withFiles).attachments == [file])
    }
}
