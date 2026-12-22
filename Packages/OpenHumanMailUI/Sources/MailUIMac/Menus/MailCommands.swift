import AppKit
import MailActions
import MailFeatures
import MailTheme
import MailUI
import SwiftUI

public struct MailCommands: Commands {
    let router: @MainActor () -> AppRouter?
    let themes: @MainActor () -> ThemeStore?

    public init(router: @escaping @MainActor () -> AppRouter?, themes: @escaping @MainActor () -> ThemeStore? = { nil }) {
        self.router = router
        self.themes = themes
    }

    public var body: some Commands {
        let router = router()
        CommandGroup(replacing: .newItem) {
            MenuItems(descriptors: Self.fileMenuDescriptors, router: router)
        }
        CommandMenu("Message") {
            MenuItems(descriptors: Self.messageMenuComposeDescriptors, router: router)
            Divider()
            MenuItems(descriptors: Self.menuDescriptors(.thread), router: router)
            Divider()
            MenuItems(descriptors: Self.menuDescriptors(.app), router: router)
        }
        CommandMenu("Go") {
            MenuItems(descriptors: Self.menuDescriptors(.navigation), router: router)
            if let router, router.showsAccountSwitcher {
                Divider()
                ForEach(Array(router.accounts.prefix(9).enumerated()), id: \.element.id) { position, state in
                    if let descriptor = Self.switchAccountDescriptors[position] {
                        MenuItem(descriptor: descriptor, router: router,
                                 title: state.account.alias ?? state.account.displayName ?? state.account.email)
                    }
                }
            }
        }
        CommandGroup(replacing: .printItem) {
            if let descriptor = Self.printConversationDescriptor {
                MenuItem(descriptor: descriptor, router: router)
            }
        }
        CommandMenu("Format") {
            MenuItems(descriptors: Self.formatMenuDescriptors, router: router)
        }
        let themes = themes()
        CommandGroup(after: .sidebar) {
            MenuItems(descriptors: Self.viewNonMessageDescriptors, router: router)
            Divider()
            MenuItems(descriptors: Self.viewMessageDescriptors, router: router)
            if let themes {
                Divider()
                AppearanceMenu(themes: themes, router: router)
                AccentMenu(themes: themes, router: router)
            }
        }
    }

    private static let menuDescriptorsByCategory: [ActionCategory: [ActionDescriptor]] = Dictionary(
        uniqueKeysWithValues: ActionCategory.allCases.map { category in
            (category, ActionCatalog.descriptors(in: category).filter(\.appearsInMenu))
        })

    public static func menuDescriptors(_ category: ActionCategory) -> [ActionDescriptor] {
        menuDescriptorsByCategory[category] ?? []
    }

    static let fileMenuIDs: [ActionID] = [.compose, .composeInWindow]
    static let fileMenuDescriptors: [ActionDescriptor] = fileMenuIDs.compactMap(ActionCatalog.descriptor)
    static let printConversationDescriptor: ActionDescriptor? = ActionCatalog.descriptor(.printConversation)
    static let switchAccountDescriptors: [ActionDescriptor?] = (1...9).map { ActionCatalog.descriptor(.switchToAccount($0)) }

    static func isComposerItem(_ descriptor: ActionDescriptor) -> Bool { descriptor.scopes == [.composer] }

    static let messageMenuComposeDescriptors: [ActionDescriptor] =
        menuDescriptors(.compose).filter { !fileMenuIDs.contains($0.id) && !isComposerItem($0) }

    static let formatMenuDescriptors: [ActionDescriptor] = menuDescriptors(.compose).filter { isComposerItem($0) }

    static func isMessageItem(_ descriptor: ActionDescriptor) -> Bool { descriptor.scopes == [.reader] }

    static let viewNonMessageDescriptors: [ActionDescriptor] = menuDescriptors(.view).filter { !isMessageItem($0) }
    static let viewMessageDescriptors: [ActionDescriptor] = menuDescriptors(.view).filter { isMessageItem($0) }

    public static func keyboardShortcut(for descriptor: ActionDescriptor) -> KeyboardShortcut? {
        guard let binding = descriptor.menuKeyEquivalent, case .character = binding.chords[0].key else { return nil }
        if descriptor.id == .zoomIn, binding == zoomInKeys { return zoomInMenuShortcut }
        return binding.keyboardShortcut
    }

    /// Zoom In answers ⌘= through the key router and the zoom key monitor; its menu item shows ⌘+, as in other Mac
    /// apps, so ⇧⌘= reaches it from any window. In a draft, ⇧⌘= still moves a date first when the caret is on one.
    static var zoomInKeys: KeyBinding { .chord("=", .command) }
    static var zoomInMenuShortcut: KeyboardShortcut { KeyboardShortcut("+", modifiers: .command) }

    /// The symbol a menu item shows beside its title: the conversation's actions, where the toolbar shows the same
    /// symbol. Text only where menu images are not available.
    @MainActor
    static func menuSymbol(for id: ActionID, features: NativeFeatures = .current) -> String? {
        guard features.menuItemImages else { return nil }
        return ReaderActions.symbol(for: id)
    }

    public static func source(for event: NSEvent.EventType?) -> ActionSource {
        event == .keyDown ? .keyboard : .menu
    }
}

struct MenuItems: View {
    let descriptors: [ActionDescriptor]
    let router: AppRouter?

    var body: some View {
        ForEach(descriptors.filter { router?.environment.actions.contains($0.id) ?? true }) { descriptor in
            if descriptor.accountPosition == nil {
                MenuItem(descriptor: descriptor, router: router)
            }
        }
    }
}

struct MenuItem: View {
    let descriptor: ActionDescriptor
    let router: AppRouter?
    var title: String?

    var body: some View {
        let enabled = router?.isEnabled(descriptor.id) ?? false
        let shown = title ?? descriptor.title
        Button {
            router?.perform(descriptor.id, source: MailCommands.source(for: NSApp.currentEvent?.type))
        } label: {
            if let symbol = MailCommands.menuSymbol(for: descriptor.id) {
                Label(shown, systemImage: symbol)
            } else {
                Text(shown)
            }
        }
        .disabled(!enabled)
        .keyboardShortcut(MailCommands.keyboardShortcut(for: router?.environment.actions.descriptor(descriptor.id) ?? descriptor))
    }
}

struct AppearanceMenu: View {
    let themes: ThemeStore
    let router: AppRouter?

    var body: some View {
        let current = themes.preferences.mode
        Menu("Appearance") {
            ForEach([AppearanceMode.light, .dark, .system], id: \.self) { mode in
                let id = ThemeActionHandler.action(for: mode)
                Toggle(mode.menuTitle, isOn: Binding(get: { current == mode }, set: { _ in router?.perform(id, source: .menu) }))
                    .disabled(!(router?.isEnabled(id) ?? false))
            }
        }
    }
}

struct AccentMenu: View {
    let themes: ThemeStore
    let router: AppRouter?

    var body: some View {
        let current = themes.resolved.accentID
        Menu("Accent") {
            ForEach(themes.library.accentIDs, id: \.self) { name in
                let id = ActionID.themeAccent(name)
                Toggle(name.prefix(1).uppercased() + name.dropFirst(),
                       isOn: Binding(get: { current == name }, set: { _ in router?.perform(id, source: .menu) }))
                    .disabled(!(router?.isEnabled(id) ?? false))
            }
        }
    }
}

extension AppearanceMode {
    var menuTitle: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .system: "System"
        }
    }
}

private extension ActionDescriptor {
    var accountPosition: Int? { id.accountPosition }
}
