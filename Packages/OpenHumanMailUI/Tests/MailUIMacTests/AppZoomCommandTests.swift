import AppKit
import MailActions
import MailFeatures
import MailTheme
import SwiftUI
import Testing
@testable import MailUI
@testable import MailUIMac

@MainActor
@Suite struct AppZoomCommandTests {
    @Test func theViewMenuListsActualSizeZoomInAndZoomOutInThatOrder() {
        let ids = MailCommands.viewNonMessageDescriptors.map(\.id)
        let zoom = ids.filter { [ActionID.zoomReset, .zoomIn, .zoomOut].contains($0) }
        #expect(zoom == [.zoomReset, .zoomIn, .zoomOut])
        let titles = [ActionID.zoomReset, .zoomIn, .zoomOut].compactMap { ActionCatalog.descriptor($0)?.title }
        #expect(titles == ["Actual Size", "Zoom In", "Zoom Out"])
    }

    @Test func theMenuShowsCommandPlusMinusAndZero() throws {
        let zoomIn = try #require(ActionCatalog.descriptor(.zoomIn))
        let zoomOut = try #require(ActionCatalog.descriptor(.zoomOut))
        let reset = try #require(ActionCatalog.descriptor(.zoomReset))
        #expect(MailCommands.keyboardShortcut(for: zoomIn) == KeyboardShortcut("+", modifiers: .command))
        #expect(MailCommands.keyboardShortcut(for: zoomOut) == KeyboardShortcut("-", modifiers: .command))
        #expect(MailCommands.keyboardShortcut(for: reset) == KeyboardShortcut("0", modifiers: .command))
        let rebound = zoomIn.rebound([.chord("z", [.command, .option])])
        #expect(MailCommands.keyboardShortcut(for: rebound) == KeyboardShortcut("z", modifiers: [.command, .option]),
                "a binding someone chose is shown as it is")
    }

    @Test func theZoomKeysWorkWhileTypingAndKeepTheDraftsDateKeys() throws {
        let table = CatalogKeyTable.build()
        let command = NSEvent.ModifierFlags.command
        #expect(table.whileTyping[KeyChord(.character("="), modifiers: command)] == .zoomIn)
        #expect(table.whileTyping[KeyChord(.character("-"), modifiers: command)] == .zoomOut)
        #expect(table.whileTyping[KeyChord(.character("0"), modifiers: command)] == .zoomReset)
        #expect(table.whileTyping[KeyChord(.character("+"), modifiers: command)] == nil)
        let composer = KeyTable.composer(ActionCatalog.all)
        #expect(composer[KeyChord(.character("+"), modifiers: command)] == .calendarComposerNextDay)
        #expect(composer[KeyChord(.character("="), modifiers: command)] == nil, "⌘= is never a draft's key")
        #expect(composer[KeyChord(.character("-"), modifiers: command)] == nil)
        #expect(KeyBindingConflicts.find(in: ActionCatalog.all).isEmpty)
    }

    @Test func commandEqualsZoomsInFromAnyWindow() {
        let zoom = AppZoom(defaults: nil)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFrontRegardless()
        #expect(AppZoomKeys.handle(Keys.event("=", code: 24, modifiers: .command, window: window), zoom: zoom))
        #expect(zoom.factor == 1.1)
        #expect(!AppZoomKeys.handle(Keys.event("+", code: 24, modifiers: [.command, .shift], window: window), zoom: zoom),
                "⇧⌘= is the menu's")
        #expect(!AppZoomKeys.handle(Keys.event("=", code: 24, modifiers: [.command, .option], window: window), zoom: zoom))
        #expect(!AppZoomKeys.handle(Keys.event("=", code: 24, window: window), zoom: zoom), "a plain = is typed")
        AppZoomKeys.routes(window)
        #expect(!AppZoomKeys.handle(Keys.event("=", code: 24, modifiers: .command, window: window), zoom: zoom),
                "a window whose key router answers ⌘= zooms once, through the router")
        AppZoomKeys.stopRouting(window)
        #expect(zoom.factor == 1.1)
    }

    @Test func nativeControlsStepWithTheZoom() {
        #expect(ZoomedSystemDefaults.controlSize(.regular, zoom: 1) == .regular)
        #expect(ZoomedSystemDefaults.controlSize(.regular, zoom: 1.1) == .regular)
        #expect(ZoomedSystemDefaults.controlSize(.regular, zoom: 1.25) == .large)
        #expect(ZoomedSystemDefaults.controlSize(.regular, zoom: 1.5) == .large)
        #expect(ZoomedSystemDefaults.controlSize(.small, zoom: 2) == .large)
        #expect(ZoomedSystemDefaults.controlSize(.regular, zoom: 1.75) == .extraLarge)
        #expect(ZoomedSystemDefaults.controlSize(.regular, zoom: 0.8) == .small)
        #expect(ZoomedSystemDefaults.controlSize(.mini, zoom: 0.8) == .mini)
        #expect(ZoomedSystemDefaults.controlSize(.extraLarge, zoom: 2) == .extraLarge)
    }

    @Test func theMainContentRebuildsTheReaderAtTheNewSize() async throws {
        let zoom = AppZoom(defaults: nil)
        let environment = AppEnvironment.fake()
        let content = MainContentViewController(router: AppRouter(environment: environment), theme: .light, zoom: zoom)
        _ = content.view
        #expect(content.reader.theme == ThemeTokens.light)
        #expect(content.reader.contentTheme == ThemeTokens.light)
        zoom.set(1.5)
        try await until { content.reader.theme == ThemeTokens.light.zoomed(1.5) }
        #expect(content.reader.contentTheme == ThemeTokens.light, "the email itself is zoomed as a page")
        #expect(content.reader.zoom == 1.5)
        #expect(content.theme == .light, "the theme as given")
    }
}
