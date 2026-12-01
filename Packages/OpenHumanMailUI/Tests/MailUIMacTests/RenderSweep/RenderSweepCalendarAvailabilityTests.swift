import AppKit
import MailFeatures
import MailModel
import MailTheme
import Testing
@testable import MailUIMac

extension RenderSweepTests {
    @Test(arguments: SweepTheme.calendarEditor)
    func calendarFreeTimesPicker(_ theme: SweepTheme) async throws {
        let (environment, now) = CalendarWindowSweep.environment()
        let w = try await SweepWindow.make(environment, theme: theme)
        defer { w.close() }
        let sidebar = try #require(environment.calendarSidebar)
        sidebar.now = { now }
        let (thread, _) = try await w.conversationWithAMiddleSender()
        _ = try await w.open(thread)
        let calendar = CalendarDateMentions.calendar(sidebar.timeZone)
        let morning = try #require(calendar.date(bySettingHour: 11, minute: 0, second: 0, of: now))
        await sidebar.reveal(CalendarDateMention(date: morning, hasTime: true, duration: 1_800), in: thread)
        try await until { sidebar.isVisible && sidebar.state == .loaded }
        sidebar.dismissPickedTime()
        let second = sidebar.timeZone.identifier == "Europe/London" ? "America/New_York" : "Europe/London"
        await sidebar.addAvailabilityZone(second)
        _ = try #require(await sidebar.suggestTimes(for: sidebar.availabilityContext(for: nil)))
        try await until { sidebar.suggestion != nil && !sidebar.isSuggesting }
        try await sweepShoot(w.window, screen: "calendar-sidebar-free-times", theme: theme)

        let shown = try #require(sidebar.dayViewDay)
        let afternoon = try #require(calendar.date(bySettingHour: 15, minute: 0, second: 0, of: shown.start))
        sidebar.dragOffered(from: afternoon, to: afternoon.addingTimeInterval(90 * 60))
        try await until { sidebar.suggestion?.isChosen == true }
        try await sweepShoot(w.window, screen: "calendar-sidebar-free-times-chosen", theme: theme)

        await sidebar.setAvailabilityRanges(true)
        try await until { sidebar.suggestion?.options.ranges == true && !sidebar.isSuggesting }
        try await sweepShoot(w.window, screen: "calendar-sidebar-free-times-ranges", theme: theme)

        await sidebar.setAvailabilityRanges(false)
        await sidebar.removeAvailabilityZone(second)
        sidebar.clearSuggestion()
        sidebar.setVisible(false)
    }
}
