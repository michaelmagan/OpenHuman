import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

@MainActor
@Suite(.serialized) struct ThreadDraftCardTests {
    private static let account = ComposeFixture.work
    private static let thread = ThreadKey(account: account, rowID: 7, gmailThreadID: GmailThreadID("thread-a"))
    private static let dana = EmailAddress(name: "Dana Ruiz", email: "dana@acme.example")
    private static let sam = EmailAddress(email: "sam@acme.example")

    private static func draft(_ id: String, minutesAgo: Double = 10, status: DraftStatus = .editing,
                              review: DraftReview = .none, fields: DraftFields? = nil) -> DraftSummary {
        DraftSummary(id: DraftKey(id), account: account, thread: thread, mode: .reply,
                     fields: fields ?? DraftFields(to: [dana], subject: "Re: Plan", bodyText: "Thanks"),
                     review: review, status: status, updatedAt: fixedNow.addingTimeInterval(-minutesAgo * 60))
    }

    @Test func theReaderKeepsUnsentDraftsOldestFirstAndLeavesOutScheduledSendingAndRejected() {
        let drafts = [
            Self.draft("newer", minutesAgo: 1), Self.draft("older", minutesAgo: 30),
            Self.draft("failed", minutesAgo: 5, status: .failed), Self.draft("scheduled", status: .scheduled),
            Self.draft("sending", status: .sending), Self.draft("rejected", review: .rejected),
            Self.draft("suggested", minutesAgo: 20, review: .pending),
        ]
        #expect(ReaderModel.threadDrafts(drafts).map(\.id.rawValue) == ["older", "suggested", "failed", "newer"])
    }

    @Test func aDraftOpenInAComposerSendingOrBeingDiscardedIsNotShownTwice() {
        let drafts = [Self.draft("a"), Self.draft("b"), Self.draft("c")]
        let shown = ComposeManager.draftCards(drafts, inUse: [DraftKey("a")], discarding: [DraftKey("c")])
        #expect(shown.map(\.id.rawValue) == ["b"])
        #expect(ComposeManager.draftCards(drafts, inUse: [], discarding: []).count == 3)
        let whileCreating = ComposeManager.draftCards(drafts, inUse: [], discarding: [], adding: false, shown: [DraftKey("b")])
        #expect(whileCreating.map(\.id.rawValue) == ["b"], "a card on screen stays; a new one waits for the composer's key")
    }

    @Test func theCardSaysDraftWithItsRecipientsAndOnlyItsOwnWords() {
        let html = "<div>Tuesday works for me.</div><div><br></div><div \(QuoteSplit.markerAttribute)>"
            + "<div>On Mon, Dana Ruiz wrote:</div><blockquote>Does Tuesday work?</blockquote></div>"
        let card = ReaderDraftCard(Self.draft("a", fields: DraftFields(to: [Self.dana], cc: [Self.sam], subject: "Re: Plan",
                                                                         bodyHTML: html)))
        #expect(card.title == "Draft")
        #expect(card.recipients == "to Dana Ruiz, sam@acme.example")
        #expect(card.preview == "Tuesday works for me.")
        #expect(card.status == nil)
        #expect(card.accessibilityLabel == "Draft, to Dana Ruiz, sam@acme.example, Tuesday works for me.")

        let plain = DraftFields(to: [Self.dana], bodyText: "Sounds good.\nSee you then.\n\nOn Mon, Dana wrote:\n> Lunch?")
        #expect(ReaderDraftCard.preview(plain) == "Sounds good. See you then.")
        #expect(ReaderDraftCard.preview(DraftFields(bodyText: "Fine\n> quoted")) == "Fine")
        #expect(ReaderDraftCard.preview(DraftFields()) == "")

        let long = String(repeating: "word ", count: 200)
        let cut = ReaderDraftCard.preview(DraftFields(bodyText: long))
        #expect(cut.hasSuffix("…") && cut.count <= ReaderDraftCard.previewLimit + 1)

        let failed = ReaderDraftCard(Self.draft("f", status: .failed, fields: DraftFields(subject: "Re: Plan")))
        #expect(failed.status == "Not sent" && failed.recipients == "No recipients")
        #expect(ReaderDraftCard(Self.draft("s", review: .pending)).title == "Suggested draft")
    }

    private func ownReplyDraft(_ f: ComposeFixture) async throws -> DraftSummary {
        var rows: [DraftSummary] = []
        do { for try await value in f.store.drafts(ComposeFixture.work, review: false) { rows = value; break } } catch {}
        return try #require(rows.first { $0.source == .user && $0.status == .editing && $0.mode == .reply && $0.thread != nil })
    }

    private func openReader(_ f: ComposeFixture, _ thread: ThreadKey) async throws -> ReaderModel {
        f.router.open(thread)
        await soon { f.router.reader?.thread == thread && f.router.reader?.state == .loaded }
        return try #require(f.router.reader)
    }

    @Test func aConversationShowsItsDraftAndContinuingItOpensItsComposerInsteadOfTheCard() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let own = try await ownReplyDraft(f)
        let thread = try #require(own.thread)
        let reader = try await openReader(f, thread)
        await soon { reader.drafts.contains { $0.id == own.id } }
        #expect(f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id })
        #expect(!reader.messages.contains { $0.id.gmailMessageID.rawValue == own.gmailDraftID?.rawValue },
                "the draft is a card, not a message as well")

        f.compose.continueDraft(own)
        await soon { f.compose.windowSession?.draftKey == own.id }
        let session = try #require(f.compose.windowSession)
        #expect(session.placement == .docked(thread), "it opens under its conversation")
        #expect(!f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id }, "the composer, not the card as well")
        #expect(!f.recorder.calls.contains("createDraft"), "the stored draft, not a second one")

        f.compose.close(session)
        await f.compose.settle()
        await soon { f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id } }
        #expect(!f.recorder.calls.contains { $0.hasPrefix("send") }, "nothing is sent")
    }

    @Test func discardOnADraftCardRemovesOnlyThatDraftAfterTheUndoWindow() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let own = try await ownReplyDraft(f)
        let thread = try #require(own.thread)
        let reader = try await openReader(f, thread)
        await soon { reader.drafts.contains { $0.id == own.id } }
        let messages = reader.messages.map(\.id)

        #expect(f.compose.discardDraft(own) != nil)
        #expect(!f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id }, "the card goes at once")
        await f.toast("Discarded draft")
        #expect(!f.recorder.calls.contains("discardDraft"), "nothing reaches Gmail inside the window")
        #expect(await f.run(.undo))
        await soon { f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id } }
        #expect(await f.draftRow(own.id) != nil)

        #expect(f.compose.discardDraft(own) != nil)
        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDraft") }
        await f.compose.settle()
        #expect(await f.draftRow(own.id) == nil)
        await soon { !reader.drafts.contains { $0.id == own.id } }
        #expect(!f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id })
        #expect(reader.messages.map(\.id) == messages, "the conversation's messages stay")
        #expect(!f.recorder.calls.contains("discardDrafts"), "only that draft, not every draft of the conversation")
        let trashed = f.recorder.commands.contains { if case .trash = $0 { true } else { false } }
        #expect(!trashed, "nothing is trashed")
        #expect(!f.recorder.calls.contains { $0.hasPrefix("send") }, "nothing is sent")
    }

    @Test func aDiscardThatFailsBringsTheCardBackWithANotice() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let own = try await ownReplyDraft(f)
        let thread = try #require(own.thread)
        let reader = try await openReader(f, thread)
        await soon { reader.drafts.contains { $0.id == own.id } }
        f.recorder.failDiscards(with: .unavailable("injected failure"))

        #expect(f.compose.discardDraft(own) != nil)
        f.discardGate.release()
        await f.compose.settle()
        await soon { f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id } }
        #expect(f.postedToasts.contains { $0.hasPrefix("Couldn't discard the draft.") })
        #expect(await f.draftRow(own.id) != nil, "the draft is kept")
    }

    @Test func aReplyScheduledAndThenCancelledShowsItsCardAgainAndItsDiscardWorks() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let own = try await ownReplyDraft(f)
        let thread = try #require(own.thread)
        var reader = try await openReader(f, thread)
        await soon { reader.drafts.contains { $0.id == own.id } }

        // Cancelled from the conversation's row action
        f.compose.continueDraft(own)
        await soon { f.compose.windowSession?.draftKey == own.id }
        var session = try #require(f.compose.windowSession)
        await f.compose.schedule(session, at: fixedNow.addingTimeInterval(7_200))
        // Scheduling from the docked composer returns to the list; the conversation is opened again
        reader = try await openReader(f, thread)
        await soon { !reader.drafts.contains { $0.id == own.id } }
        guard case .started(let cancelling) = f.compose.cancelScheduledSend(in: thread) else {
            Issue.record("expected the cancel to start")
            return
        }
        await cancelling.value
        await soon { reader.drafts.contains { $0.id == own.id } }
        #expect(f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id },
                "the scheduled composer no longer hides the draft")
        #expect(f.compose.scheduled.isEmpty, "the scheduled composer is let go")

        // Cancelled somewhere else: the stored draft is back to a plain draft
        f.compose.continueDraft(own)
        await soon { f.compose.windowSession?.draftKey == own.id }
        session = try #require(f.compose.windowSession)
        await f.compose.schedule(session, at: fixedNow.addingTimeInterval(7_200))
        // Scheduling from the docked composer returns to the list; the conversation is opened again
        reader = try await openReader(f, thread)
        await soon { !reader.drafts.contains { $0.id == own.id } }
        try await f.store.cancelScheduledSend(own.id)
        await soon { reader.drafts.contains { $0.id == own.id } }
        #expect(f.compose.draftCards(reader.drafts, in: reader.thread).contains { $0.id == own.id })

        let card = try #require(reader.drafts.first { $0.id == own.id })
        #expect(f.compose.discardDraft(card) != nil, "Discard on the card is not refused")
        f.discardGate.release()
        await f.compose.settle()
        #expect(await f.draftRow(own.id) == nil)
        #expect(!f.recorder.calls.contains { $0.hasPrefix("send") })
    }
}
