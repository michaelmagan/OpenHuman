import AppKit
import MailActions
import MailFakes
import MailFeatures
import MailModel
import MailTheme
import MailUI
import OpenHumanCore
import Testing
@testable import MailUIMac

@MainActor
enum DraftCardWindow {
    static func replyDraft(_ w: InlineReplyWindow) async throws -> DraftSummary {
        let account = try #require(w.router.accounts.first?.account)
        var rows: [DraftSummary] = []
        for try await value in w.environment.data.drafts(account.id, review: false) {
            rows = value
            break
        }
        return try #require(rows.first { $0.source == .user && $0.status == .editing && $0.mode == .reply && $0.thread != nil })
    }

    static func card(_ w: InlineReplyWindow, _ key: DraftKey) async throws -> DraftCardView {
        try await until { w.reader.draftViews[key]?.superview != nil }
        w.window.contentView?.layoutSubtreeIfNeeded()
        return try #require(w.reader.draftViews[key])
    }
}

@MainActor
@Suite(.serialized) struct DraftCardWindowTests {
    static let frameName = "dev.openhuman.tests.draft-card"

    @Test func aConversationsDraftSitsAfterItsMessagesAndOpensInPlaceOfItsCard() async throws {
        let w = try await InlineReplyWindow.make(frameName: Self.frameName)
        defer { w.close() }
        let draft = try await DraftCardWindow.replyDraft(w)
        let thread = try #require(draft.thread)
        let model = try await w.open(thread)
        let card = try await DraftCardWindow.card(w, draft.id)
        #expect(w.reader.draftViews.count == 1, "one card for one draft")
        #expect(card.titleLabel.stringValue == "Draft")
        #expect(card.recipientsLabel.stringValue.hasPrefix("to "))
        #expect(card.previewText == ReaderDraftCard.preview(draft.fields) && !card.previewText.isEmpty)
        let color = card.titleLabel.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        #expect(color == w.reader.theme.component.row.draft.nsColor, "the list's Draft colour")
        let last = try #require(model.messages.last.flatMap { w.reader.messageViews[$0.id] })
        #expect(card.convert(card.bounds, to: nil).maxY <= last.convert(last.bounds, to: nil).minY + 0.5,
                "after the conversation's messages")
        #expect(!model.messages.contains { $0.id.gmailMessageID.rawValue == draft.gmailDraftID?.rawValue })

        card.editButton.performClick(nil)
        let composer = try await w.inlineComposer()
        #expect(composer.session.draftKey == draft.id && composer.session.placement == .docked(thread))
        try await until { w.reader.draftViews.isEmpty }
        #expect(composer.hostMessage != nil, "the composer docks under the conversation")

        w.environment.compose.close(composer.session)
        await w.environment.compose.settle()
        _ = try await DraftCardWindow.card(w, draft.id)
        #expect(w.reader.inlineComposer == nil)
    }

    @Test func discardHidesTheCardWithAnUndoToastAndUndoBringsItBack() async throws {
        let w = try await InlineReplyWindow.make(frameName: Self.frameName)
        defer { w.close() }
        let draft = try await DraftCardWindow.replyDraft(w)
        let thread = try #require(draft.thread)
        let model = try await w.open(thread)
        let messages = model.messages.map(\.id)
        let card = try await DraftCardWindow.card(w, draft.id)

        card.discardButton.performClick(nil)
        try await until { w.reader.draftViews.isEmpty }
        try await until { w.environment.notices.toasts.contains { $0.message == "Discarded draft" } }
        let toast = try #require(w.environment.notices.toasts.first { $0.message == "Discarded draft" })
        #expect(toast.actionTitle == "Undo")
        #expect(model.messages.map(\.id) == messages, "the conversation's messages stay")

        await w.environment.notices.activate(toast.id)
        _ = try await DraftCardWindow.card(w, draft.id)
        let store = try #require(w.environment.data as? FakeMailStore)
        #expect(store.sentMessages.isEmpty, "nothing was sent")
    }
}

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OH_SNAPSHOT_DIR"] != nil))
struct DraftCardSnapshotTests {
    @Test(arguments: [(640.0, AppearanceMode.light), (1100.0, .light), (640.0, .dark), (1100.0, .dark)])
    func draftCard(width: Double, mode: AppearanceMode) async throws {
        let w = try await InlineReplyWindow.make(size: NSSize(width: width, height: 820), mode: mode,
                                                 frameName: "dev.openhuman.tests.draft-card-shots")
        defer { w.close() }
        let draft = try await DraftCardWindow.replyDraft(w)
        _ = try await w.open(try #require(draft.thread))
        let card = try await DraftCardWindow.card(w, draft.id)
        w.reader.focusView.scrollToVisible(card.convert(card.bounds, to: w.reader.focusView))
        let tag = "\(Int(width))-\(mode.rawValue)"
        let shots = InlineReplySnapshotTests()
        try await shots.shoot(w, "draft-card-\(tag)")
        card.plate.look = .hover
        try await shots.shoot(w, "draft-card-\(tag)-hover")
    }
}
