import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

// An action must land on the conversation the user saw. When its target changed under the keypress, it is refused with
// a notice, never retargeted.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ActionTargetingSafetyTests {
    private static let dana = EmailAddress(name: "Dana Ruiz", email: "dana@example.com")

    private func inInbox(_ f: ActionFixture, _ key: ThreadKey) -> Bool {
        f.store.labelNames(of: key).contains { $0.uppercased() == "INBOX" }
    }

    private func openReadAndHold(_ f: ActionFixture) async throws -> (ThreadRow, ReaderModel, MessageKey) {
        await untilObserved { f.router.list?.state == .loaded && f.rows.count == 10 }
        let row = try #require(f.rows.first { !$0.isUnread })
        f.router.open(row.id)
        let reader = try #require(f.router.reader)
        await untilObserved { reader.state == .loaded && !reader.messages.isEmpty }
        reader.noteInteraction()
        let later = row.lastMessageAt + 3_600
        let arrived = f.store.deliverMessage(account: row.id.account, to: row.id, from: Self.dana, at: later)
        await untilObserved { reader.pendingMessages == [arrived] }
        return (row, reader, arrived)
    }

    // MARK: Messages held behind the reader's new-messages bar

    @Test(arguments: [ActionID.markDone, .trash, .spam])
    func anActionWithHeldMessagesShowsThemAndChangesNothing(_ id: ActionID) async throws {
        let f = ActionFixture(options: .init(remoteAck: .manual))
        let (row, reader, arrived) = try await openReadAndHold(f)

        #expect(await f.run(id))
        await f.toast("New message shown. Nothing was changed.")
        #expect(reader.pendingMessages.isEmpty && reader.messages.last?.id == arrived, "the held reply is shown")
        #expect(f.router.reader?.thread == row.id, "the reader stays on the conversation")
        #expect(f.env.undo?.stack.isEmpty == true, "no change was made")
        #expect(f.store.serverLabels(of: arrived).contains(GmailLabelID("INBOX")), "the unseen reply keeps the Inbox")
        #expect(inInbox(f, row.id) && !f.store.isInTrash(row.id))

        #expect(await f.run(id), "with everything shown, the next press acts")
        #expect(f.env.undo?.stack.count == 1)
        #expect(!inInbox(f, row.id))
    }

    @Test func starWithHeldMessagesShowsThemAndStarsNothing() async throws {
        let f = ActionFixture(options: .init(remoteAck: .manual))
        let (_, reader, arrived) = try await openReadAndHold(f)
        let ran = await f.run(.toggleStar)
        #expect(ran)
        await f.toast("New message shown. Nothing was changed.")
        #expect(reader.pendingMessages.isEmpty, "the held reply is shown")
        #expect(f.env.undo?.stack.isEmpty == true, "no change was made")
        let labels = f.store.serverLabels(of: arrived)
        #expect(!labels.contains(GmailLabelID("STARRED")), "the unseen reply is not starred")
    }

    @Test func markReadOnOpenLeavesHeldMessagesUnread() async throws {
        let f = ActionFixture(options: .init(remoteAck: .manual))
        let (row, reader, arrived) = try await openReadAndHold(f)
        let state = try #require(f.router.active)
        let handler = try #require(f.env.actions.threadActions)
        let shown = reader.messages.map { s in
            MessageSummary(id: s.summary.id, from: s.summary.from, to: s.summary.to, cc: s.summary.cc,
                           bcc: s.summary.bcc, date: s.summary.date, snippet: s.summary.snippet, isUnread: true,
                           attachments: s.summary.attachments)
        }
        let before = f.env.undo?.stack.count

        #expect(handler.markReadWhenShown(row.id, shown: shown, in: state) == nil, "no conversation-wide store write")
        #expect(f.store.serverLabels(of: arrived).contains(GmailLabelID("UNREAD")), "the held reply stays unread")
        #expect(reader.pendingMessages == [arrived])
        #expect(f.env.undo?.stack.count == before)
    }

    // MARK: The cursor row removed by another device

    @Test func aKeyRightAfterTheCursorRowVanishedDoesNothing() async throws {
        let f = ActionFixture()
        await f.loaded(10)
        let list = try #require(f.router.list)
        list.displacementGrace = 3_600
        let keys = list.rows.map(\.id)
        list.setCursor(keys[2])

        f.store.removeThreads([keys[2]])
        await untilObserved { list.row(for: keys[2]) == nil }
        #expect(list.cursor == keys[3], "the cursor moved on by itself")
        #expect(list.cursorRecentlyDisplaced)

        for id in [ActionID.markDone, .trash, .spam, .toggleStar] {
            #expect(await f.run(id), "\(id.rawValue) is answered, not passed on")
        }
        await f.toast("That conversation just left the list. Nothing was changed.")
        #expect(f.env.undo?.stack.isEmpty == true, "nothing acted on the neighbour")
        #expect(list.row(for: keys[3]) != nil && inInbox(f, keys[3]) && !f.store.isInTrash(keys[3]))

        list.cursorDisplacedAt = .distantPast
        #expect(!list.cursorRecentlyDisplaced)
        #expect(await f.run(.markDone), "once the moment has passed the row on screen is the target")
        #expect(!inInbox(f, keys[3]))
        #expect(f.env.undo?.stack.last?.threads == [keys[3]])
    }

    @Test func movingTheCursorAfterwardsActsOnTheChosenRow() async throws {
        let f = ActionFixture()
        await f.loaded(10)
        let list = try #require(f.router.list)
        list.displacementGrace = 3_600
        let keys = list.rows.map(\.id)
        list.setCursor(keys[2])
        f.store.removeThreads([keys[2]])
        await untilObserved { list.row(for: keys[2]) == nil }
        #expect(list.cursorRecentlyDisplaced)

        #expect(list.moveCursor(by: 1))
        #expect(!list.cursorRecentlyDisplaced, "a key the user pressed after the change chose the row")
        #expect(await f.run(.markDone))
        #expect(f.env.undo?.stack.last?.threads == [keys[4]])
    }

    @Test func theUsersOwnArchiveDoesNotBlockTheNextKey() async throws {
        let f = ActionFixture()
        await f.loaded(10)
        let list = try #require(f.router.list)
        list.displacementGrace = 3_600
        let keys = list.rows.map(\.id)
        #expect(await f.run(.markDone))
        await f.loaded(9)
        #expect(list.cursor == keys[1] && !list.cursorRecentlyDisplaced)
        #expect(await f.run(.markDone))
        await f.loaded(8)
        #expect(f.env.undo?.stack.last?.threads == [keys[1]])
    }

    @Test func theDisplacementLastsOnlyAMoment() async throws {
        let clock = IntentClock()
        let store = FakeMailStore(corpus: .make(threadCount: 5, now: fixedNow))
        let model = ThreadListModel(data: store, location: .system(.inbox), account: AccountID(1),
                                    now: { clock.now })
        model.start()
        await untilObserved { model.rows.count == 5 }
        let gone = model.rows[1].id
        model.setCursor(gone)
        #expect(!model.cursorRecentlyDisplaced)
        store.removeThreads([gone])
        await untilObserved { model.rows.count == 4 }
        #expect(model.cursorRecentlyDisplaced)
        clock.advance(ThreadListModel.cursorDisplacementGrace / 2)
        #expect(model.cursorRecentlyDisplaced)
        clock.advance(ThreadListModel.cursorDisplacementGrace)
        #expect(!model.cursorRecentlyDisplaced)

        let other = model.rows[3].id
        store.removeThreads([model.rows[0].id])
        await untilObserved { model.rows.count == 3 }
        #expect(model.cursor != nil && !model.cursorRecentlyDisplaced, "a row other than the cursor's displaces nothing")
        #expect(model.index(of: other) != nil)
    }

    // MARK: Checked conversations removed by another device

    @Test func checksThatVanishedDoNotFallBackToTheCursor() async throws {
        let f = ActionFixture()
        await f.loaded(10)
        let list = try #require(f.router.list)
        let state = try #require(f.router.active)
        list.attach(selection: state.selection)
        let keys = list.rows.map(\.id)
        list.click(keys[1], toggling: true)
        list.click(keys[3], toggling: true)
        list.setCursor(keys[5])
        #expect(state.selection.checked == [keys[1], keys[3]])

        f.store.removeThreads([keys[1], keys[3]])
        await untilObserved { list.rows.count == 8 }
        #expect(state.selection.checked.isEmpty && state.selection.checksVanished)
        #expect(list.cursor == keys[5] && !list.cursorRecentlyDisplaced)

        #expect(await f.run(.trash))
        await f.toast("The checked conversations are no longer here. Nothing was changed.")
        #expect(f.env.undo?.stack.isEmpty == true)
        #expect(!f.store.isInTrash(keys[5]) && list.row(for: keys[5]) != nil)
        #expect(!state.selection.checksVanished, "refused once, with a notice")

        #expect(await f.run(.trash))
        #expect(f.store.isInTrash(keys[5]))
    }

    @Test func checksPartlyGoneStillActOnTheRest() async throws {
        let f = ActionFixture()
        await f.loaded(10)
        let list = try #require(f.router.list)
        let state = try #require(f.router.active)
        list.attach(selection: state.selection)
        let keys = list.rows.map(\.id)
        list.click(keys[1], toggling: true)
        list.click(keys[3], toggling: true)
        list.setCursor(keys[5])
        f.store.removeThreads([keys[1]])
        await untilObserved { list.rows.count == 9 }
        #expect(state.selection.checked == [keys[3]] && !state.selection.checksVanished)
        #expect(await f.run(.markDone))
        #expect(f.env.undo?.stack.last?.threads == [keys[3]])
        #expect(inInbox(f, keys[5]))
    }

    @Test func theUsersOwnBatchActionLeavesNoVanishedFlag() async throws {
        let f = ActionFixture()
        await f.loaded(10)
        let list = try #require(f.router.list)
        let state = try #require(f.router.active)
        list.attach(selection: state.selection)
        let keys = list.rows.map(\.id)
        list.click(keys[1], toggling: true)
        list.click(keys[2], toggling: true)
        #expect(await f.run(.markDone))
        await f.loaded(8)
        #expect(state.selection.checked.isEmpty && !state.selection.checksVanished)
        let cursor = try #require(list.cursor)
        #expect(await f.run(.markDone))
        #expect(f.env.undo?.stack.last?.threads == [cursor])
    }

    // MARK: One-conversation actions while other rows are checked

    @Test func oneConversationActionsRefuseWhileOtherRowsAreChecked() async throws {
        let f = ActionFixture()
        await f.loaded(10)
        let list = try #require(f.router.list)
        let state = try #require(f.router.active)
        list.attach(selection: state.selection)
        let keys = list.rows.map(\.id)
        list.click(keys[1], toggling: true)
        list.click(keys[3], toggling: true)
        list.setCursor(keys[5])
        let corrections: [ActionID] = [.classificationNotImportant, .classificationMarkImportant,
                                       .classificationSetLabel(try #require(ActionID.classificationLabelCategories.first))]
        for id in [ActionID.blockSender, .blockDomain, .moveToImportant] + corrections {
            let title = try #require(ActionCatalog.descriptor(id)).title
            #expect(f.registry.availability(id, host: f.router)
                    == .disabled(.needs(action: title, context: "nothing else is checked")), "\(id)")
        }
        var refused: [(ActionID, DisabledReason)] = []
        f.registry.onRefused = { refused.append(($0, $1)) }
        #expect(await f.run(.blockSender), "refused with a reason, not ignored")
        #expect(refused.map(\.0) == [.blockSender])
        #expect(f.env.undo?.stack.isEmpty == true && inInbox(f, keys[5]), "the cursor row is left alone")

        func blockSender() -> ActionAvailability { f.registry.availability(.blockSender, host: f.router) }
        list.click(keys[5], toggling: true)
        list.setCursor(keys[5])
        #expect(blockSender() != .enabled, "the cursor row checked with others is still several")
        state.selection.clearChecked()
        list.click(keys[1], toggling: true)
        list.setCursor(keys[5])
        #expect(blockSender() != .enabled, "one row checked and the cursor on another")
        state.selection.clearChecked()
        list.click(keys[5], toggling: true)
        list.setCursor(keys[5])
        #expect(blockSender() == .enabled, "only the cursor row checked is one conversation")
        state.selection.clearChecked()
        #expect(blockSender() == .enabled, "no checks: the cursor row")
    }

    @Test func remindMeTakesTheCheckedRowsNotTheCursor() async throws {
        let f = ActionFixture()
        await f.loaded(10)
        let list = try #require(f.router.list)
        let state = try #require(f.router.active)
        list.attach(selection: state.selection)
        let keys = list.rows.map(\.id)
        list.click(keys[1], toggling: true)
        list.click(keys[3], toggling: true)
        list.setCursor(keys[5])
        #expect(await f.run(.remind))
        guard case .remindPicker(let targets)? = f.presenter.shown.last else {
            Issue.record("no reminder picker")
            return
        }
        #expect(targets == [keys[1], keys[3]])
    }

    @Test func checkingAgainClearsTheVanishedFlag() {
        let selection = SelectionModel()
        let a = ThreadKey(account: AccountID(1), rowID: 1, gmailThreadID: GmailThreadID("a"))
        let b = ThreadKey(account: AccountID(1), rowID: 2, gmailThreadID: GmailThreadID("b"))
        selection.toggle(a)
        selection.prune(keeping: [], vanished: true)
        #expect(selection.checked.isEmpty && selection.checksVanished)
        selection.toggle(b)
        #expect(!selection.checksVanished)
        selection.prune(keeping: [], vanished: false)
        #expect(!selection.checksVanished, "the user's own removals are not a vanished selection")
        selection.toggle(a)
        selection.prune(keeping: [], vanished: true)
        selection.clearChecked()
        #expect(!selection.checksVanished)
    }
}
