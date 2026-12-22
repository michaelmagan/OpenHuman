import Foundation
import MailFeatures
import MailModel
import OpenHumanCore
import OpenHumanStore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanMailLive

/// The Remind me picker reads a conversation's reminder through the live adapter: these run it on a real store, so a
/// fake that fills the fields itself can't hide a gap.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ReminderDetailAdapterTests {
    private let due = Date(timeIntervalSince1970: 1_792_000_000)

    private func seeded() throws -> (MailStore, ThreadRef, MailStoreAdapter) {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        _ = try store.upsertMessages([.fixture("m1", thread: "t1", labels: ["INBOX"])], account: account, generation: 1)
        let ref = try #require(try store.thread(account: account, gmailThreadID: GmailThreadID("t1")))
        return (store, ref, MailStoreAdapter(store: store))
    }

    /// Plays Gmail's part: every queued change succeeds and every label it asks for is created.
    private func drain(_ store: MailStore, account: AccountID) throws {
        for _ in 0..<20 {
            let batch = try store.claimReadyOperations(account: account, now: Date().addingTimeInterval(1), limit: 100,
                                                       ownerID: "test")
            if batch.isEmpty { return }
            for op in batch {
                let outcome: OperationOutcome = switch op.payload {
                case let .createLabel(name):
                    .labelCreated(LabelUpsert(gmailLabelID: GmailLabelID("Label_\(op.id.rawValue)"), name: name, type: "user"))
                default: .labelsApplied
                }
                try store.complete(op.id, outcome: outcome)
            }
        }
    }

    private func detail(_ adapter: MailStoreAdapter, _ ref: ThreadRef) async throws -> ConversationDetail? {
        for try await value in adapter.threadDetail(MailStoreAdapter.threadKey(ref)) { return value }
        return nil
    }

    @Test func anIfNoReplyReminderInGmailLabelsIsTheCurrentReminderAndKeepsItsCondition() async throws {
        let (store, ref, adapter) = try seeded()
        _ = try store.apply(.setReminder(ref, dueAt: due, condition: .ifNoReply), origin: .app)
        try drain(store, account: ref.accountID)

        let conversation = try #require(try await detail(adapter, ref))
        let reminder = try #require(conversation.reminder)
        #expect(reminder.dueAt == ScheduleStamp.floorToMinute(due) && reminder.kind == .ifNoReply)
        #expect(conversation.snooze == nil, "a reminder stamp is the reminder, not a snooze")

        let picker = TimePickerModel(kind: .remind, targets: [conversation.id]) { _ in }
        await picker.load(from: adapter)
        #expect(picker.currentLine?.hasPrefix("Current: ") == true)
        #expect(picker.currentLine?.hasSuffix("(if no reply)") == true)
        #expect(picker.onlyIfNoReply, "a new time keeps the condition unless the box is unticked")
        #expect(picker.rows.last?.title == TimePickerModel.cancelTitle)
    }

    @Test func aPlainAndASomedayReminderAreShownByThePicker() async throws {
        let (store, ref, adapter) = try seeded()
        _ = try store.apply(.snooze([ref], until: due), origin: .app)
        try drain(store, account: ref.accountID)
        var conversation = try #require(try await detail(adapter, ref))
        #expect(conversation.reminder?.kind == .always && conversation.reminder?.dueAt == ScheduleStamp.floorToMinute(due))

        _ = try store.apply(.snooze([ref], until: ReminderItem.someday), origin: .app)
        try drain(store, account: ref.accountID)
        conversation = try #require(try await detail(adapter, ref))
        #expect(conversation.reminder?.isSomeday == true)
        let picker = TimePickerModel(kind: .remind, targets: [conversation.id]) { _ in }
        await picker.load(from: adapter)
        #expect(picker.currentLine == "Current: Someday")
    }

    @Test func aConversationWithoutAReminderHasNoCurrentTime() async throws {
        let (_, ref, adapter) = try seeded()
        let conversation = try #require(try await detail(adapter, ref))
        #expect(conversation.reminder == nil && conversation.snooze == nil)
    }

    @Test func aLocalReminderAnOlderSnoozeAndAnUnreadableStampMap() throws {
        let account = AccountID(1)
        let date = Date(timeIntervalSince1970: 1_791_795_600)
        let ref = ThreadRef(accountID: account, rowID: ThreadRowID(rawValue: 7), gmailThreadID: GmailThreadID("t7"))
        let thread = ThreadListItem(
            id: ThreadRowID(rawValue: 7), ref: ref, subject: "Plan", snippet: "p", participantsDisplay: "Dana",
            participants: [], messageCount: 0, unreadCount: 0, isUnread: false, draftCount: 0, attachmentCount: 0,
            isStarred: false, isImportant: false, userLabelIDs: [], lastMessageAt: date, sortAt: date,
            snoozedUntil: nil, reminderAt: nil, scheduledSendAt: nil, hasPendingChanges: false)
        func map(_ snooze: SnoozeInfo?, _ reminder: ReminderInfo? = nil) -> ConversationDetail {
            MailStoreAdapter.conversation(ThreadDetail(thread: thread, messages: [], labels: [], drafts: [],
                                                       snooze: snooze, reminder: reminder))
        }
        let local = map(SnoozeInfo(wakeAt: due, labelName: "OpenHuman/Reminder/20261231T0900Z", stampLabelCount: 1),
                        ReminderInfo(id: "r1", dueAt: date, condition: .ifNoReply))
        #expect(local.reminder?.id == "r1" && local.reminder?.dueAt == date && local.reminder?.kind == .ifNoReply)
        #expect(local.snooze == nil, "a thread with a local reminder shows only that one")

        let older = map(SnoozeInfo(wakeAt: due, labelName: "OpenHuman/Snoozed/20261231T0900Z", stampLabelCount: 2))
        #expect(older.reminder == nil && older.snooze == .until(due, stampCount: 2))

        let unreadable = map(SnoozeInfo(wakeAt: nil, labelName: nil, stampLabelCount: 1))
        #expect(unreadable.reminder == nil && unreadable.snooze == .wakeTimeUnknown)
    }
}
