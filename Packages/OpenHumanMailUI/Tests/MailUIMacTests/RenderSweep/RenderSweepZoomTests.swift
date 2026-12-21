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

/// The main window at app zoom levels: the list, a conversation, the palette and a settings page. 80% and 200% are
/// the ends of the range; 200% is also drawn at the main window's minimum size.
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
            try await w.cursorAndHover()
            try await settleWindowChrome(of: w.window)
            try await sweepShoot(w.window, screen: "\(slug)-inbox", theme: theme)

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
        for zoom in [0.8, 2.0] {
            AppZoom.shared.set(zoom, saving: false)
            defer { AppZoom.shared.set(1, saving: false) }
            let slug = Self.zoomSlug(zoom)
            let w = try await SweepWindow.make(SweepWindow.environment(), theme: theme, size: NSSize(width: 960, height: 600))
            defer { w.close() }
            try await w.cursorAndHover()
            try await settleWindowChrome(of: w.window)
            try await sweepShoot(w.window, screen: "\(slug)-min-window-inbox", theme: theme)
            let (thread, _) = try await w.longestConversation()
            _ = try await w.open(thread)
            try await sweepShoot(w.window, screen: "\(slug)-min-window-reader", theme: theme, settle: .milliseconds(700))
        }
    }

    @Test(arguments: SweepTheme.systemLightAndDark)
    func zoomedSettingsPage(_ theme: SweepTheme) async throws {
        let environment = SweepWindow.environment()
        for zoom in Self.zoomLevels {
            AppZoom.shared.set(zoom, saving: false)
            defer { AppZoom.shared.set(1, saving: false) }
            let store = theme.makeStore()
            let width = SettingsMetrics.windowWidth - SettingsMetrics.sidebarWidth - 1
            let page = sweepStandaloneWindow(SettingsPageScaffold(title: "General") {
                CleanupRulesSection(model: CleanupRulesModel(settings: environment.settings), canEdit: true)
            }, store: store, size: NSSize(width: width, height: 500))
            defer { page.orderOut(nil) }
            try await sweepShoot(page, screen: "\(Self.zoomSlug(zoom))-settings", theme: theme, settle: .milliseconds(700))
        }
    }
}
