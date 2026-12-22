import AppKit
import MailActions
import MailFakes
import MailFeatures
import MailModel
import MailTheme
import SwiftUI
import Testing
@testable import MailUI
@testable import MailUIMac

/// The app at zoom levels 80, 100, 150 and 200%: the main window with its sidebar (inbox, reader, palette, toasts),
/// the calendar pane and the calendar column, a pop-out composer that stays open while the zoom changes, and the
/// Settings window at the size it grows to. The main window is also drawn at its minimum size for each level, with the
/// sidebar shown and hidden.
extension RenderSweepTests {
    static let zoomLevels: [Double] = [0.8, 1, 1.5, 2]

    static func zoomSlug(_ zoom: Double) -> String { "zoom-\(Int((zoom * 100).rounded()))" }

    @Test(arguments: SweepTheme.systemLightAndDark)
    func zoomedMainWindow(_ theme: SweepTheme) async throws {
        for zoom in Self.zoomLevels {
            AppZoom.shared.set(zoom, saving: false)
            defer { AppZoom.shared.set(1, saving: false) }
            let slug = Self.zoomSlug(zoom)
            let w = try await SweepWindow.make(SweepWindow.environment(), theme: theme)
            defer { w.close() }
            w.router.isLabelSidebarVisible = true
            try await w.cursorAndHover()
            try await settleWindowChrome(of: w.window)
            try await sweepShoot(w.window, screen: "\(slug)-inbox", theme: theme)

            let notices = w.environment.notices
            notices.post("Marked 3 conversations done.", style: .undo, actionTitle: "Undo", shortcut: "⌘Z", duration: nil,
                         holdsWindow: true)
            notices.post("Label “Clients” added.", style: .info, duration: nil)
            try await until { notices.toasts.count == 2 }
            try await sweepShoot(w.window, screen: "\(slug)-toasts", theme: theme)
            for toast in notices.toasts { notices.dismiss(toast.id) }

            let (thread, _) = try await w.longestConversation()
            _ = try await w.open(thread)
            try await sweepShoot(w.window, screen: "\(slug)-reader", theme: theme, settle: .milliseconds(700))

            #expect(w.router.perform(.commandPalette))
            if case .palette(let palette) = w.environment.overlays.overlay {
                palette.query = "zoom"
                try await sweepShoot(w.window, screen: "\(slug)-palette", theme: theme)
            } else {
                Issue.record("the palette is up at \(slug)")
            }
        }
    }

    @Test(arguments: SweepTheme.systemLightAndDark)
    func zoomedMainWindowAtItsMinimumSize(_ theme: SweepTheme) async throws {
        for zoom in Self.zoomLevels {
            AppZoom.shared.set(zoom, saving: false)
            defer { AppZoom.shared.set(1, saving: false) }
            let slug = Self.zoomSlug(zoom)
            let minimum = NSSize(width: NativeMetrics.Window.minWidth, height: NativeMetrics.Window.minHeight)
            let w = try await SweepWindow.make(SweepWindow.environment(calendar: true), theme: theme, size: minimum)
            defer { w.close() }
            w.router.isLabelSidebarVisible = true
            try await w.cursorAndHover()
            try await settleWindowChrome(of: w.window)
            try await sweepShoot(w.window, screen: "\(slug)-min-window-inbox", theme: theme)
            let (thread, _) = try await w.longestConversation()
            _ = try await w.open(thread)
            try await sweepShoot(w.window, screen: "\(slug)-min-window-reader", theme: theme, settle: .milliseconds(700))

            if let calendar = w.environment.calendarSidebar {
                calendar.setVisible(true)
                try await sweepShoot(w.window, screen: "\(slug)-min-window-calendar-column", theme: theme,
                                     settle: .milliseconds(700))
                w.router.isLabelSidebarVisible = false
                try await sweepShoot(w.window, screen: "\(slug)-min-window-calendar-column-no-sidebar", theme: theme,
                                     settle: .milliseconds(700))
                calendar.setVisible(false)
            } else {
                Issue.record("the calendar column is available at \(slug)")
            }
        }
    }

    @Test(arguments: SweepTheme.systemLightAndDark)
    func zoomedCalendarPane(_ theme: SweepTheme) async throws {
        for zoom in Self.zoomLevels {
            AppZoom.shared.set(zoom, saving: false)
            defer { AppZoom.shared.set(1, saving: false) }
            let (environment, now) = CalendarWindowSweep.environment()
            let w = try await SweepWindow.make(environment, theme: theme)
            defer { w.close() }
            let model = try #require(environment.calendarWindow)
            let sidebar = try #require(environment.calendarSidebar)
            model.now = { now }
            sidebar.now = { now }
            await model.open(.week, source: .keyboard)
            try await until { model.state == .loaded && model.events.count > 10 }
            try await sweepShoot(w.window, screen: "\(Self.zoomSlug(zoom))-calendar-week", theme: theme)
            await model.close()
        }
    }

    /// One pop-out composer, opened at actual size and left open while the zoom steps through the levels: each step
    /// gives its window the new theme and resizes it with the zoom, as `ComposerWindows` does.
    @Test(arguments: SweepTheme.systemLightAndDark)
    func zoomedComposerWindowFollowsTheZoom(_ theme: SweepTheme) async throws {
        defer { AppZoom.shared.set(1, saving: false) }
        AppZoom.shared.set(1, saving: false)
        let environment = SweepWindow.environment()
        // The compose manager writes from the first account, which the router binds when it starts
        environment.router.start()
        try await until { environment.router.list?.state == .loaded }
        let store = theme.makeStore()
        let session = try #require(environment.compose.openNew(placement: .modal))
        session.subject = "Planning notes"
        let scene = ComposerWindowScene(session: session, manager: environment.compose, theme: store.zoomedResolved)
        let hosting = NSHostingController(rootView: scene)
        let frame = NSRect(origin: NSPoint(x: -6000, y: -6000), size: ComposerHostMetrics.windowSize)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentViewController = hosting
        window.setFrame(window.frameRect(forContentRect: frame), display: true)
        ComposerWindows.style(window, theme: store.zoomedResolved)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        var shown = 1.0
        for zoom in Self.zoomLevels {
            AppZoom.shared.set(zoom, saving: false)
            hosting.rootView.theme = store.zoomedResolved
            ComposerWindows.follow(window, from: shown, to: zoom)
            shown = zoom
            try await sweepShoot(window, screen: "\(Self.zoomSlug(zoom))-composer-window", theme: theme,
                                 settle: .milliseconds(700))
        }
    }

    @Test(arguments: SweepTheme.systemLightAndDark)
    func zoomedSettingsPage(_ theme: SweepTheme) async throws {
        let environment = SweepWindow.environment()
        for zoom in Self.zoomLevels {
            AppZoom.shared.set(zoom, saving: false)
            defer { AppZoom.shared.set(1, saving: false) }
            let store = theme.makeStore()
            let width = SettingsMetrics.idealWindowWidth - SettingsMetrics.sidebarWidth - 1
            let page = sweepStandaloneWindow(SettingsPageScaffold(title: "General") {
                CleanupRulesSection(model: CleanupRulesModel(settings: environment.settings), canEdit: true)
            }, store: store, size: NSSize(width: width, height: SettingsMetrics.idealWindowHeight))
            defer { page.orderOut(nil) }
            try await sweepShoot(page, screen: "\(Self.zoomSlug(zoom))-settings", theme: theme, settle: .milliseconds(700))
        }
    }
}
