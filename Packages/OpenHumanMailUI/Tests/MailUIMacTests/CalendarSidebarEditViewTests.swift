import AppKit
import MailFakes
import MailFeatures
import MailModel
import MailTheme
import SwiftUI
import Testing
@testable import MailUIMac

private let utc = TimeZone(identifier: "UTC")!
private let owner = "robin@example.test"

private func at(_ hour: Int, _ minute: Int = 0) -> Date {
    CalendarDateMentions.calendar(utc).date(from: DateComponents(year: 2026, month: 10, day: 14, hour: hour, minute: minute))!
}

@MainActor
@Suite(.serialized) struct CalendarSidebarEditViewTests {
    private func fixture(series: String? = nil) async throws -> (AppEnvironment, CalendarWindowModel, FakeCalendar) {
        let event = CalendarEvent(id: "sync", title: "Design sync", start: at(10), end: at(10, 30), organizerIsMe: true,
                                  location: "Room 1", recurringEventID: series)
        let fake = FakeCalendar(events: [event], info: CalendarProviderInfo(name: "Google Calendar", account: owner),
                                abilities: [.respond, .editDetails, .remove, .editFull])
        let env = AppEnvironment.fake(corpus: .small, options: .init(remoteAck: .immediate), featureFlags: FeatureFlags(),
                                      calendar: fake)
        let sidebar = try #require(env.calendarSidebar)
        sidebar.timeZone = utc
        sidebar.now = { at(9) }
        let model = try #require(env.calendarWindow)
        model.timeZone = utc
        model.now = { at(9) }
        #expect(await model.editInSidebar(event, calendarKey: owner))
        return (env, model, fake)
    }

    private func host(_ model: CalendarWindowModel) -> (NSWindow, NSHostingView<AnyView>) {
        let width = CGFloat(ResolvedTheme.light.component.sidebar.width)
        let root = CalendarSidebarEditOverlay(window: model)
            .environment(\.theme, ResolvedTheme.light).frame(width: width, height: 700)
        HostedAccessibility.setAssistiveClient(true)
        let hosting = NSHostingView(rootView: AnyView(root))
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: width, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.close()
        HostedAccessibility.setAssistiveClient(false)
    }

    private func patches(_ fake: FakeCalendar) -> [(CalendarEventPatch, CalendarRecurrenceScope)] {
        fake.calls.compactMap { if case .patch(_, let patch, let scope, _) = $0 { (patch, scope) } else { nil } }
    }

    @Test func theCardShowsTheEventsFieldsAndSaveSendsTheChange() async throws {
        let (env, model, fake) = try await fixture()
        defer { withExtendedLifetime(env) {} }
        let (window, hosting) = host(model)
        defer { close(window) }
        for id in ["calendar.edit", "calendar.edit.title", "calendar.edit.allDay", "calendar.edit.close",
                   "calendar.edit.cancel", "calendar.edit.openInCalendar"] {
            _ = try await HostedAccessibility.control(id, in: hosting)
        }
        let save = try await HostedAccessibility.control("calendar.edit.save", in: hosting)
        #expect(!save.isEnabled, "nothing to save before a change")
        model.card?.form?.title = "Design review"
        try await until {
            HostedAccessibility.elements(in: hosting).first { $0.identifier == "calendar.edit.save" }?.isEnabled == true
        }
        #expect(try await HostedAccessibility.control("calendar.edit.save", in: hosting).press())
        try await until { !patches(fake).isEmpty }
        #expect(patches(fake).first?.0.title == "Design review" && patches(fake).first?.1 == .thisEvent)
        try await until { model.sidebarCard == nil }
        try await until { env.undo?.stack.isEmpty == false }
    }

    @Test func cancelClosesTheCardAndSendsNothing() async throws {
        let (env, model, fake) = try await fixture()
        defer { withExtendedLifetime(env) {} }
        let (window, hosting) = host(model)
        defer { close(window) }
        model.card?.form?.title = "Not kept"
        #expect(try await HostedAccessibility.control("calendar.edit.cancel", in: hosting).press())
        try await until { model.sidebarCard == nil }
        #expect(patches(fake).isEmpty && fake.allEvents.first?.title == "Design sync")
    }

    @Test func aRepeatingEventAsksInTheCardBeforeSaving() async throws {
        let (env, model, fake) = try await fixture(series: "weekly")
        defer { withExtendedLifetime(env) {} }
        let (window, hosting) = host(model)
        defer { close(window) }
        model.card?.form?.title = "Weekly design sync"
        await model.saveCard()
        #expect(model.sidebarScopeQuestion != nil && patches(fake).isEmpty)
        for scope in CalendarRecurrenceScope.allCases {
            let button = try await HostedAccessibility.control("calendar.edit.scope.\(scope.rawValue)", in: hosting)
            #expect(button.label == scope.title)
        }
        #expect(try await HostedAccessibility.control("calendar.edit.scope.allEvents", in: hosting).press())
        try await until { !patches(fake).isEmpty }
        #expect(patches(fake).first?.1 == .allEvents && patches(fake).first?.0.title == "Weekly design sync")
        try await until { env.undo?.stack.isEmpty == false }
    }

    @Test func theCardFitsTheSidebarInBothThemes() async throws {
        let (env, model, _) = try await fixture()
        defer { withExtendedLifetime(env) {} }
        for theme in [ResolvedTheme.light, .dark] {
            let width = CGFloat(theme.component.sidebar.width)
            let hosting = NSHostingView(rootView: CalendarSidebarEditOverlay(window: model)
                .environment(\.theme, theme).frame(width: width, height: 700))
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: 700)
            hosting.layoutSubtreeIfNeeded()
            #expect(hosting.fittingSize.width == width)
            snapshot(hosting, name: "calendar-sidebar-event-edit-\(theme.appearance)")
        }
    }

    private func snapshot(_ view: NSView, name: String) {
        guard let dir = ProcessInfo.processInfo.environment["OH_SNAPSHOT_DIR"],
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }
}
