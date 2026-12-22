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

/// "Remind me": the one picker on h, the one Reminders list and the row markers. Its settings render with every
/// settings page in the app half (`settings-general-full`, `settings-notifications`).
extension RenderSweepTests {
    @Test(arguments: SweepTheme.builtIns)
    func remindMePicker(_ theme: SweepTheme) async throws {
        let w = try await SweepWindow.make(SweepOverlayFixture.environment(), theme: theme)
        defer { w.close() }
        let overlays = w.environment.overlays
        SweepOverlayFixture.pinClock(overlays)
        w.router.perform(.nextThread)

        #expect(w.router.perform(.remind))
        let single = try SweepOverlayFixture.timePicker(overlays)
        single.onlyIfNoReply = true
        try await sweepShoot(w.window, screen: "remind-me-picker-if-no-reply", theme: theme)
        let someday = try #require(single.rows.firstIndex { $0.kind == .someday })
        single.moveCursor(by: someday - single.cursor)
        try await sweepShoot(w.window, screen: "remind-me-picker-someday", theme: theme)
        overlays.dismiss()

        w.router.perform(.toggleCheck)
        w.router.perform(.nextThread)
        w.router.perform(.toggleCheck)
        #expect(w.router.perform(.remind))
        let several = try SweepOverlayFixture.timePicker(overlays)
        #expect(several.targets.count == 2 && !several.offersOnlyIfNoReply)
        try await sweepShoot(w.window, screen: "remind-me-picker-several", theme: theme)
        overlays.dismiss()
    }

    @Test(arguments: SweepTheme.lightAndDark)
    func remindMePickerCurrent(_ theme: SweepTheme) async throws {
        let w = try await SweepWindow.make(SweepOverlayFixture.environment(), theme: theme)
        defer { w.close() }
        let overlays = w.environment.overlays
        SweepOverlayFixture.pinClock(overlays)
        let account = try #require(w.router.accounts.first?.account)
        let rows = try await w.environment.data.threadPage(.system(.inbox), account: account.id, after: nil, limit: 8).rows
        try #require(rows.count >= 3)
        let handler = try #require(w.environment.actions.threadActions)
        _ = await handler.remind(rows[0].id, at: SweepOverlayFixture.reminderDue, kind: .ifNoReply, host: w.router)?.value
        SweepOverlayFixture.dismissToasts(w.environment)

        overlays.present(.remindPicker(targets: [rows[0].id]))
        let current = try SweepOverlayFixture.timePicker(overlays)
        try await until { current.currentLine != nil }
        #expect(current.onlyIfNoReply && current.rows.last?.title == TimePickerModel.cancelTitle)
        try await sweepShoot(w.window, screen: "remind-me-picker-current", theme: theme)
        overlays.dismiss()

        overlays.present(.remindPicker(targets: [rows[0].id, rows[1].id]))
        let mixed = try SweepOverlayFixture.timePicker(overlays)
        try await until { mixed.current == .mixed }
        try await sweepShoot(w.window, screen: "remind-me-picker-mixed", theme: theme)
        overlays.dismiss()
    }

    @Test(arguments: SweepTheme.builtIns)
    func remindersListAndRowMarkers(_ theme: SweepTheme) async throws {
        let w = try await SweepWindow.make(SweepOverlayFixture.environment(), theme: theme)
        defer { w.close() }
        let account = try #require(w.router.accounts.first?.account)
        let rows = try await w.environment.data.threadPage(.system(.inbox), account: account.id, after: nil, limit: 8).rows
        try #require(rows.count >= 4)
        let handler = try #require(w.environment.actions.threadActions)
        let due = SweepOverlayFixture.reminderDue
        _ = await handler.remind(rows[0].id, at: due, kind: .always, host: w.router)?.value
        _ = await handler.remind(rows[1].id, at: due.addingTimeInterval(86_400), kind: .ifNoReply, host: w.router)?.value
        _ = await handler.remind(rows[2].id, at: ReminderItem.someday, kind: .always, host: w.router)?.value
        _ = await handler.remind([rows[3].id], at: due.addingTimeInterval(3 * 86_400), host: w.router)?.value
        SweepOverlayFixture.dismissToasts(w.environment)

        #expect(w.router.perform(.goReminders))
        try await until { w.router.list?.location == .system(.reminders) && w.router.list?.state == .loaded }
        try await until { w.router.list?.ifNoReplyThreads.contains(rows[1].id) == true }
        try await sweepShoot(w.window, screen: "list-reminders", theme: theme)

        w.router.go(to: .system(.allMail))
        try await until { w.router.list?.location == .system(.allMail) && w.router.list?.state == .loaded }
        try await sweepShoot(w.window, screen: "list-reminder-bell", theme: theme)
    }

    @Test(arguments: SweepTheme.lightAndDark)
    func listReminderMarkers(_ theme: SweepTheme) async throws {
        let rows = [
            ListPolishRow(subject: "Returned by a reminder", unread: true, chips: [.reminderReturned]),
            ListPolishRow(subject: "Returned, with a label", unread: false,
                          chips: [.reminderReturned, ThreadRowChip(kind: .label, title: "Clients", color: "#fb4c2f")]),
            ListPolishRow(subject: "Comes back only if no one replies", unread: false, chips: [.ifNoReply]),
            ListPolishRow(subject: "If no reply, under the cursor", unread: false, chips: [.ifNoReply], state: .cursor),
            ListPolishRow(subject: "A reminder is set", unread: false, chips: [], indicators: [.reminder]),
            ListPolishRow(subject: "Starred, with a reminder", unread: true, chips: [], indicators: [.starred, .reminder]),
        ]
        let window = ListPolishWindow(rows: rows, theme: theme)
        defer { window.close() }
        try await sweepShoot(window.window, screen: "list-reminder-markers", theme: theme)
    }
}
