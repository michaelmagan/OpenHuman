import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

@MainActor
@Suite(.timeLimit(.minutes(2))) struct SchedulePickerTests {
    @Test func hOpensTheRemindPickerOnTheCursorAndAChoiceSetsAReminderWithUndo() async throws {
        let f = OverlayFixture()
        await f.loaded(10)
        let key = try #require(f.router.list?.cursor)
        #expect(await f.run(.remind))
        let picker = try #require(f.timePicker)
        #expect(picker.kind == .remind && picker.targets == [key])
        #expect(picker.title == "Remind me…")
        #expect(picker.footer == "Leaves your Inbox until then. Syncs through Gmail to your other devices.")
        picker.chooseNumber(2)
        #expect(f.center.overlay.isNone, "a choice closes the card")
        await f.settled()
        #expect(f.hasToast("Reminder set for "))
        #expect(!f.rows.contains { $0.id == key }, "a reminder leaves the Inbox")
        #expect(try await Self.reminders(f).map(\.thread) == [key])
        #expect(await f.run(.undo))
        #expect(try await Self.reminders(f).isEmpty)
        await untilObserved { f.rows.contains { $0.id == key } }
    }

    @Test func aReminderFromAnotherDeviceIsShownAsTheCurrentTime() async throws {
        let f = OverlayFixture()
        await f.loaded(10)
        let key = try #require(f.router.list?.cursor)
        let first = Date(timeIntervalSince1970: 1_791_000_000 + 2 * 86_400)
        f.store.simulateOtherInstallSnooze(key, until: first)
        f.center.present(.remindPicker(targets: [key]))
        let picker = try #require(f.timePicker)
        await untilObserved { picker.currentLine != nil }
        #expect(picker.current == .snoozedUntil(ScheduleStamp.floorToMinute(first)))
        #expect(picker.rows.last?.title == "Cancel reminder")
        picker.chooseNumber(2)
        await f.settled()
        #expect(f.hasToast("Reminder set for "))
        let placed = try await Self.reminders(f).filter { $0.thread == key }
        #expect(placed.count == 1, "the new time replaces the old one")
        #expect(placed.first.map { $0.dueAt != ScheduleStamp.floorToMinute(first) } == true)
        #expect(try await Self.snooze(of: key, f) == nil, "the old reminder is gone")
        #expect(await f.run(.undo))
        await f.settled()
        #expect(try await Self.snooze(of: key, f)?.wakeAt == ScheduleStamp.floorToMinute(first), "undo restores the old time")
        #expect(try await Self.reminders(f).filter { $0.thread == key }.isEmpty)
    }

    @Test func doneInRemindersDropsTheReminderAndUndoBringsItBack() async throws {
        let f = OverlayFixture()
        await f.loaded(10)
        let key = try #require(f.router.list?.cursor)
        let due = fixedNow.addingTimeInterval(2 * 86_400)
        await f.registry.threadActions?.remind(key, at: due, kind: .ifNoReply, host: f.router)?.value
        f.router.go(to: .system(.reminders))
        await untilObserved { f.rows.contains { $0.id == key } }
        f.router.list?.setCursor(key)
        #expect(await f.run(.markDone))
        await f.settled()
        #expect(f.hasToast("Marked done"))
        #expect(!f.rows.contains { $0.id == key }, "the row leaves Reminders")
        #expect(try await Self.reminders(f).isEmpty)
        f.router.go(to: .system(.inbox))
        await f.settled()
        #expect(!f.rows.contains { $0.id == key }, "and stays archived")
        #expect(await f.run(.undo))
        await f.settled()
        let back = try await Self.reminders(f)
        #expect(back.map(\.thread) == [key] && back.first?.kind == .ifNoReply)
    }

    @Test func doneOnTwoRemindersAtOneTimeUndoesBothWithTheirConditions() async throws {
        let f = OverlayFixture()
        await f.loaded(10)
        let keys = Array(f.rows.prefix(2).map(\.id))
        let due = fixedNow.addingTimeInterval(2 * 86_400)
        await f.registry.threadActions?.remind(keys[0], at: due, kind: .always, host: f.router)?.value
        await f.registry.threadActions?.remind(keys[1], at: due, kind: .ifNoReply, host: f.router)?.value
        f.router.go(to: .system(.reminders))
        await untilObserved { keys.allSatisfy { key in f.rows.contains { $0.id == key } } }
        let list = try #require(f.router.list)
        list.setCursor(keys[0])
        for key in keys { f.router.active?.selection.toggle(key) }
        #expect(await f.run(.markDone))
        await f.settled()
        #expect(f.hasToast("Marked 2 conversations done"))
        #expect(try await Self.reminders(f).filter { keys.contains($0.thread) }.isEmpty)
        #expect(await f.run(.undo))
        await f.settled()
        let back = try await Self.reminders(f).filter { keys.contains($0.thread) }
        #expect(Set(back.map(\.thread)) == Set(keys))
        #expect(back.first { $0.thread == keys[0] }?.kind == .always)
        #expect(back.first { $0.thread == keys[1] }?.kind == .ifNoReply)
        #expect(back.allSatisfy { $0.dueAt == ScheduleStamp.floorToMinute(due) || $0.dueAt == due })
    }

    @Test func severalConversationsShowACurrentTimeOnlyWhenTheyShareIt() async throws {
        let f = OverlayFixture()
        await f.loaded(10)
        let keys = Array(f.rows.prefix(3).map(\.id))
        let due = fixedNow.addingTimeInterval(2 * 86_400)
        await f.registry.threadActions?.remind(keys[0], at: due, kind: .always, host: f.router)?.value

        f.center.present(.remindPicker(targets: [keys[0], keys[1]]))
        let mixed = try #require(f.timePicker)
        await untilObserved { mixed.currentLine != nil }
        #expect(mixed.current == .mixed && mixed.currentLine == "Current: different times")
        #expect(!mixed.isWakeTimeUnknown && !mixed.onlyIfNoReply)
        mixed.close()

        await f.registry.threadActions?.remind(keys[1], at: due, kind: .always, host: f.router)?.value
        f.center.present(.remindPicker(targets: [keys[0], keys[1]]))
        let shared = try #require(f.timePicker)
        await untilObserved { shared.currentLine != nil }
        #expect(shared.current == .reminder(due, .always))
        shared.close()

        f.center.present(.remindPicker(targets: [keys[1], keys[2]]))
        let partly = try #require(f.timePicker)
        await untilObserved { partly.currentLine != nil }
        #expect(partly.current == .mixed, "the first one's reminder is not shown as the selection's")
    }

    @Test func aMalformedReminderOffersCancelAndANewTime() async throws {
        let corpus = FakeCorpus.rich(threadCount: 120, now: fixedNow)
        let unknown = corpus.mailboxes[0].threads[10].row.id
        let f = OverlayFixture(corpus: corpus)
        await f.loaded()
        f.center.present(.remindPicker(targets: [unknown]))
        let picker = try #require(f.timePicker)
        await untilObserved { picker.isWakeTimeUnknown }
        #expect(picker.currentLine == "Current: time unknown")
        #expect(picker.rows.map(\.title) == ["Cancel reminder", "Pick a new time…"])
        picker.confirm()
        #expect(f.center.overlay.isNone)
        await f.settled()
        #expect(f.hasToast("Reminder cancelled, back in Inbox"))
        #expect(try await Self.snooze(of: unknown, f) == nil)
        f.center.present(.remindPicker(targets: [unknown]))
        let again = try #require(f.timePicker)
        again.apply(snooze: .wakeTimeUnknown, reminder: nil)
        again.moveCursor(by: 1)
        again.confirm()
        #expect(again.rows.contains { $0.title == "Tomorrow morning" } && !again.isWakeTimeUnknown)
    }

    @Test func anExistingReminderOfTheCorpusIsShownByThePicker() async throws {
        let corpus = FakeCorpus.rich(threadCount: 120, now: fixedNow)
        let withReminder = corpus.mailboxes[0].threads[11].row.id
        let f = OverlayFixture(corpus: corpus)
        await f.loaded()
        f.center.present(.remindPicker(targets: [withReminder]))
        let picker = try #require(f.timePicker)
        await untilObserved { picker.currentLine != nil }
        #expect(picker.currentLine?.hasPrefix("Current: ") == true)
        #expect(picker.rows.last?.title == "Cancel reminder")
    }

    @Test func hRemindsWithTheCheckboxAndShowsAndReplacesAnExistingReminder() async throws {
        let f = OverlayFixture()
        await f.loaded(10)
        let key = try #require(f.router.list?.cursor)
        #expect(await f.run(.remind))
        var picker = try #require(f.timePicker)
        #expect(picker.kind == .remind && picker.offersOnlyIfNoReply && !picker.onlyIfNoReply)
        #expect(picker.rows.contains { $0.title == "Tomorrow morning" } && picker.rows.contains { $0.title == "Someday" })
        picker.onlyIfNoReply = true
        picker.chooseNumber(2)
        await f.settled()
        #expect(f.hasToast("Reminder set for "))
        #expect(f.env.notices.toasts.contains { $0.message.hasSuffix("if no reply") })
        let placed = try await Self.reminders(f)
        #expect(placed.map(\.thread) == [key] && placed.first?.kind == .ifNoReply)
        await untilObserved { !f.rows.contains { $0.id == key } }
        f.router.go(to: .system(.reminders))
        await untilObserved { f.rows.first { $0.id == key }?.reminderAt != nil }
        f.router.list?.setCursor(key)
        let first = try #require(f.rows.first { $0.id == key }?.reminderAt)

        #expect(await f.run(.remind))
        picker = try #require(f.timePicker)
        await untilObserved { picker.currentLine?.hasPrefix("Current: ") == true }
        #expect(picker.currentLine?.hasSuffix("(if no reply)") == true)
        #expect(picker.rows.last?.title == "Cancel reminder")
        picker.chooseNumber(3)
        await f.settled()
        let reminders = try await Self.reminders(f)
        #expect(reminders.count == 1, "replaced, not added")
        #expect(reminders.first?.dueAt != placed.first?.dueAt)
        await untilObserved { f.rows.first { $0.id == key }?.reminderAt.map { $0 != first } == true }

        #expect(await f.run(.remind))
        picker = try #require(f.timePicker)
        await untilObserved { picker.rows.last?.title == "Cancel reminder" }
        picker.choose(picker.rows.last!)
        await f.settled()
        #expect(f.hasToast("Reminder cancelled, back in Inbox"))
        #expect(try await Self.reminders(f).isEmpty)
        await untilObserved { !f.rows.contains { $0.id == key } }
        #expect(await f.run(.undo))
        #expect(try await Self.reminders(f).map(\.thread) == [key])
        await untilObserved { f.rows.first { $0.id == key }?.reminderAt != nil }
    }

    @Test func theRemindersLocationListsSoonestFirst() async throws {
        let f = OverlayFixture()
        await f.loaded(10)
        let keys = f.rows.prefix(3).map(\.id)
        let later = fixedNow.addingTimeInterval(5 * 86_400)
        let sooner = fixedNow.addingTimeInterval(1 * 86_400)
        let middle = fixedNow.addingTimeInterval(3 * 86_400)
        for (key, date) in zip(keys, [later, sooner, middle]) {
            await f.registry.threadActions?.remind(key, at: date, kind: .always, host: f.router)?.value
        }
        f.router.go(to: .system(.reminders))
        await untilObserved { f.router.list?.rows.count == 3 }
        #expect(f.rows.map(\.id) == [keys[1], keys[2], keys[0]])
        #expect(f.rows.compactMap(\.reminderAt) == [sooner, middle, later])
    }

    @Test func withTheReturnSchedulerOffRemindMeStillWorks() async throws {
        let f = OverlayFixture(flags: FeatureFlags().with(.snooze, false))
        await f.loaded(10)
        #expect(f.registry.availability(.remind, host: f.router) == .enabled)
        #expect(await f.run(.remind), "h still opens the picker")
        #expect(f.timePicker?.kind == .remind)
    }

    @Test func withTheRemindersFlagOffThereIsNoKeyPaletteEntryOrLocation() async throws {
        let f = OverlayFixture(flags: FeatureFlags().with(.reminders, false))
        await f.loaded(10)
        #expect(await f.run(.remind) == false, "the key passes on")
        #expect(await f.run(.clearReminder) == false)
        #expect(f.center.overlay.isNone)
        #expect(!f.env.modules.locations.contains { $0.location == .system(.reminders) })
        #expect(!f.registry.descriptors.contains { [.remind, .snooze, .unsnooze, .clearReminder].contains($0.id) })
        await f.run(.commandPalette)
        let palette = try #require(f.palette)
        palette.query = "remind"
        #expect(palette.isEmptyResult, "no remind entry, only the mail-search fallback: \(palette.entries.map(\.title))")
        let sheet = ShortcutHelpModel(descriptors: f.registry.descriptors)
        #expect(!sheet.allLines.contains { $0.action == .remind }, "its key is gone from the shortcut sheet")
    }

    @Test func theSendLaterCardIsAvailableToTheComposer() async throws {
        let f = OverlayFixture()
        await f.loaded(10)
        var scheduled: Date?
        f.center.presentSendLater { scheduled = $0 }
        let picker = try #require(f.timePicker)
        #expect(picker.kind == .sendLater && picker.title == "Send later…")
        picker.chooseNumber(1)
        #expect(scheduled == fixedNow.addingTimeInterval(3_600))
    }

    static func snooze(of key: ThreadKey, _ f: OverlayFixture) async throws -> SnoozeState? {
        for try await detail in f.env.data.threadDetail(key) { return detail?.snooze }
        return nil
    }

    static func reminders(_ f: OverlayFixture) async throws -> [ReminderItem] {
        for try await items in f.env.data.reminders(nil) { return items }
        return []
    }
}

extension OverlayCenter.Overlay {
    var isNone: Bool {
        if case .none = self { true } else { false }
    }
}
