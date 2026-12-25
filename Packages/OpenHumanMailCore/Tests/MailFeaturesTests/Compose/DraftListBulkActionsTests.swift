import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

/// A row in Drafts or Scheduled is a draft: Delete discards every checked draft as one undoable change, and the
/// conversation actions (done, spam, labels, snooze, read) are refused there instead of acting on the conversation.
@MainActor
@Suite(.serialized) struct DraftListBulkActionsTests {
    private func fixture() -> (ComposeFixture, OpenDraftRegistry) {
        let f = ComposeFixture()
        let registry = OpenDraftRegistry()
        f.compose.openDrafts = registry
        return (f, registry)
    }

    private func drafts(_ f: ComposeFixture) async -> [DraftSummary] {
        do { for try await rows in f.store.drafts(ComposeFixture.work, review: false) { return rows } } catch {}
        return []
    }

    private func show(_ f: ComposeFixture, _ location: MailLocation, rows: Int) async {
        f.router.go(to: location)
        await soon {
            f.router.location == location && f.router.list?.state == .loaded && (f.router.list?.rows.count ?? 0) >= rows
        }
    }

    private func listed(_ f: ComposeFixture) -> [ThreadKey] { f.router.list?.rows.map(\.id) ?? [] }

    private func trashCommands(_ f: ComposeFixture) -> Int {
        f.recorder.commands.filter { if case .trash = $0 { true } else { false } }.count
    }

    private func discardCalls(_ f: ComposeFixture) -> Int {
        f.recorder.calls.filter { $0 == "discardDrafts" }.count
    }

    // A second scheduled reply, so Scheduled has several rows to check
    private func scheduleAnotherReply(_ f: ComposeFixture) async throws {
        let all = await drafts(f)
        let reply = try #require(all.first { $0.source == .user && $0.status == .editing && $0.mode == .reply })
        try await f.store.scheduleSend(reply.id, at: fixedNow.addingTimeInterval(3 * 86_400))
    }

    @Test func deleteWithEveryDraftCheckedDiscardsThemAllWithOneUndo() async throws {
        let (f, _) = fixture()
        await f.loaded()
        await show(f, .system(.drafts), rows: 2)
        let rows = listed(f)
        try #require(rows.count >= 2)
        let before = await drafts(f)
        let filed = before.filter { draft in draft.thread.map { rows.contains($0) } == true }
        #expect(await f.run(.checkAll))
        #expect(f.router.active?.selection.checked == Set(rows))

        #expect(await f.run(.trash))
        await soon { listed(f).isEmpty }
        await f.toast("Deleted \(rows.count) drafts")
        let entry = try #require(f.env.undo?.stack.last)
        #expect(String(localized: entry.title) == "Deleted \(rows.count) drafts")
        #expect(Set(entry.threads) == Set(rows), "one entry for the whole batch")
        #expect(discardCalls(f) == 0, "nothing reaches Gmail inside the window")

        #expect(await f.run(.undo))
        await soon { Set(listed(f)) == Set(rows) }
        for draft in filed {
            let row = await f.draftRow(draft.id)
            #expect(row != nil, "undo keeps every draft")
        }
        f.discardGate.release()
        await f.settled()
        #expect(discardCalls(f) == 0, "an undone delete never reaches Gmail")
        #expect(trashCommands(f) == 0)
    }

    @Test func deleteWithSomeDraftsCheckedDiscardsOnlyThoseAfterTheWindow() async throws {
        let (f, _) = fixture()
        await f.loaded()
        await show(f, .system(.drafts), rows: 3)
        let rows = listed(f)
        try #require(rows.count >= 3)
        let chosen = Array(rows[0...1])
        let kept = rows[2]
        f.router.list?.setCursor(chosen[0])
        #expect(await f.run(.toggleCheck))
        #expect(await f.run(.extendSelectionDown))
        #expect(f.router.active?.selection.checked == Set(chosen))
        let before = await drafts(f)
        let going = before.filter { draft in draft.thread.map { chosen.contains($0) } == true }
        let staying = before.filter { $0.thread == kept }
        try #require(!going.isEmpty && !staying.isEmpty)

        #expect(await f.run(.trash))
        await soon { !listed(f).contains(chosen[0]) && !listed(f).contains(chosen[1]) }
        await f.toast("Deleted 2 drafts")
        #expect(listed(f).contains(kept))
        f.discardGate.release()
        await soon { discardCalls(f) == 1 }
        await f.settled()
        #expect(discardCalls(f) == 1, "one delete for the batch")
        for draft in going {
            let row = await f.draftRow(draft.id)
            #expect(row == nil)
        }
        for draft in staying {
            let row = await f.draftRow(draft.id)
            #expect(row != nil, "an unchecked draft stays")
        }
        #expect(trashCommands(f) == 0, "the conversations' own messages are not trashed")
    }

    @Test func deleteInScheduledHoldsBackEverySendAndOneUndoPutsEveryScheduleBack() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        try await scheduleAnotherReply(f)
        await show(f, .system(.scheduled), rows: 2)
        let rows = listed(f)
        try #require(rows.count >= 2)
        let before = await drafts(f)
        let scheduled = before.filter { draft in
            draft.status == .scheduled && draft.thread.map { rows.contains($0) } == true
        }
        try #require(scheduled.count >= 2)
        #expect(await f.run(.checkAll))

        #expect(await f.run(.trash))
        await soon { listed(f).isEmpty }
        await f.toast("Deleted \(rows.count) drafts")
        await soon { scheduled.allSatisfy { registry.isOpen($0.id) } }
        #expect(!f.recorder.calls.contains("send") && f.store.sentMessages.isEmpty)
        // The schedules are off in the store before Undo, so the checks below see them put back, not still there
        for draft in scheduled {
            let id = draft.id
            await eventuallyAsync { await f.draftRow(id)?.status != .scheduled }
        }

        #expect(await f.run(.undo))
        await soon { Set(listed(f)) == Set(rows) }
        for draft in scheduled {
            let id = draft.id
            await eventuallyAsync { await f.draftRow(id)?.status == .scheduled }
            let row = await f.draftRow(id)
            #expect(row?.sendAt == draft.sendAt, "the schedule taken off for the window is back")
            #expect(!registry.isOpen(id), "undo lets it go again")
        }

        #expect(await f.run(.checkAll))
        #expect(await f.run(.trash))
        await soon { scheduled.allSatisfy { registry.isOpen($0.id) } }
        f.discardGate.release()
        await soon { discardCalls(f) == 1 }
        await f.settled()
        for draft in scheduled {
            let row = await f.draftRow(draft.id)
            #expect(row == nil)
            #expect(!registry.isOpen(draft.id))
        }
        #expect(trashCommands(f) == 0)
        #expect(!f.recorder.calls.contains("send") && f.store.sentMessages.isEmpty)
    }

    @Test(arguments: [MailLocation.system(.drafts), .system(.scheduled)])
    func conversationActionsAreRefusedOnDraftRows(_ location: MailLocation) async throws {
        let (f, _) = fixture()
        await f.loaded()
        try await scheduleAnotherReply(f)
        await show(f, location, rows: 2)
        let rows = listed(f)
        #expect(await f.run(.checkAll))
        let calls = f.recorder.calls.count
        let commands = f.recorder.commands.count
        let shown = f.env.overlays.showing
        let refused = ActionRules.draftListBlocked.sorted { $0.rawValue < $1.rawValue }
        for id in refused {
            let availability = f.env.actions.availability(id, host: f.router)
            #expect(availability != .enabled, "\(id) is not offered in \(location)")
            await f.run(id)
        }
        #expect(f.env.overlays.overlay.isNone, "no picker opens for a label, move or snooze")
        #expect(f.env.overlays.showing == shown, "not even briefly")
        #expect(f.recorder.calls.count == calls && f.recorder.commands.count == commands, "nothing reaches Gmail")
        #expect(Set(listed(f)) == Set(rows), "every row stays")
        #expect(f.router.active?.selection.checked == Set(rows), "the checks stay for an action that applies")
        #expect(f.env.actions.availability(.markDone, host: f.router) == .disabled(.unavailable("Mark done")))
        #expect(f.env.actions.availability(.trash, host: f.router) == .enabled, "Delete discards the drafts")
        #expect(f.env.actions.availability(.toggleStar, host: f.router) == .enabled)
    }

    @Test func checksDoNotCarryIntoDraftsFromAnotherList() async throws {
        let (f, _) = fixture()
        await f.loaded()
        f.router.go(to: .system(.inbox))
        await soon { (f.router.list?.rows.count ?? 0) >= 2 }
        #expect(await f.run(.checkAll))
        #expect(f.router.active?.selection.checked.isEmpty == false)
        await show(f, .system(.drafts), rows: 1)
        #expect(f.router.active?.selection.checked.isEmpty == true, "a mixed selection can't be made across lists")
        let context = f.router.actionContext()
        #expect(context.selection.allSatisfy { listed(f).contains($0) })
    }
}
