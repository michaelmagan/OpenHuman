import AppKit
import MailFeatures
import MailTheme
import MailUI
import SwiftUI

public struct ComposerHostView: View {
    let manager: ComposeManager
    @Environment(\.theme) private var theme

    public init(manager: ComposeManager) {
        self.manager = manager
        ComposerWindows.shared.install(on: manager)
    }

    public var body: some View {
        ZStack(alignment: .top) {
            if let session = manager.windowSession, session.placement == .modal {
                modalCard(session)
            } else if let message = manager.shownSending {
                sendingCard(message)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task { manager.restoreOpenDrafts() }
        .onAppear { ComposerWindows.shared.theme = theme }
        .onChange(of: theme) { _, new in ComposerWindows.shared.theme = new }
    }

    private func modalCard(_ session: ComposeSession) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                card(session, editorMinHeight: ComposerHostMetrics.editorMin(for: session), focusBody: session.mode != .new)
                    .padding(.top, ComposerHostMetrics.modalTop)
                    .padding(.horizontal, theme.space7)
                    .padding(.bottom, theme.space7)
                    .frame(maxWidth: .infinity)
            }
            .environment(\.composerReveal, ComposerReveal { _ in
                proxy.scrollTo(ComposerReveal.sendBarID, anchor: .bottom)
            })
        }
        .background(theme.bgCanvas.color)
        .id(session.id)
    }

    private func sendingCard(_ message: SendingMessage) -> some View {
        ScrollView {
            SendingCard(message: message, manager: manager)
                .padding(.top, ComposerHostMetrics.modalTop)
                .padding(.horizontal, theme.space7)
                .padding(.bottom, theme.space7)
                .frame(maxWidth: .infinity)
        }
        .background(theme.bgCanvas.color)
        .id(message.id)
    }

    private func card(_ session: ComposeSession, editorMinHeight: CGFloat, focusBody: Bool) -> some View {
        ComposerCard(session: session, manager: manager, onClose: { manager.close(session) }) {
            ComposerBody(session: session, manager: manager, theme: theme.tokens, focusOnAppear: focusBody,
                         placeholder: ComposerEditor.placeholder(for: session.mode), onClose: { manager.close(session) })
                .frame(minHeight: editorMinHeight, maxHeight: .infinity)
        }
        .floatsCompletions()
    }
}

enum ComposerHostMetrics {
    static var modalTop: CGFloat { AppZoom.scaled(48) }
    static var editorMinModal: CGFloat { AppZoom.scaled(240) }
    static var windowSize: NSSize { NSSize(width: AppZoom.scaled(720), height: AppZoom.scaled(640)) }

    // With the AI panel open the empty part of the body gives way, so the panel and the Send bar fit in the window
    @MainActor
    static func editorMin(for session: ComposeSession) -> CGFloat {
        session.aiPanel == nil ? editorMinModal : ComposerMetrics.editorMinDocked
    }
    /// The body's least height in a pop-out window. It does not grow past actual size, so at 175-200% a window that the
    /// screen keeps from growing with the zoom still shows the Send bar without scrolling.
    @MainActor
    static func windowEditorMin(for session: ComposeSession) -> CGFloat {
        min(editorMin(for: session), session.aiPanel == nil ? 240 : 96)
    }
    static var windowMinSize: NSSize { NSSize(width: AppZoom.scaled(520), height: AppZoom.scaled(420)) }
}

@MainActor
public final class ComposerWindows: NSObject, NSWindowDelegate {
    public static let shared = ComposerWindows()

    private var windows: [UUID: NSWindow] = [:]
    private var hosts: [UUID: NSHostingController<ComposerWindowScene>] = [:]
    private var managers: [UUID: ComposeManager] = [:]
    /// The main window's theme at the app zoom. A change, a zoom step among them, reaches the open windows at once.
    public var theme: ResolvedTheme = .light {
        didSet {
            guard theme != oldValue else { return }
            let zoom = AppZoom.shared.factor
            defer { shownZoom = zoom }
            for (id, window) in windows {
                Self.style(window, theme: theme)
                hosts[id]?.rootView.theme = theme
                Self.follow(window, from: shownZoom, to: zoom)
            }
        }
    }
    /// The zoom the open windows are sized for.
    private var shownZoom = AppZoom.shared.factor

    public func install(on manager: ComposeManager) {
        guard manager.openWindow == nil else { return }
        manager.openWindow = { [weak self, weak manager] session in
            guard let self, let manager else { return }
            self.show(session, manager: manager)
        }
        manager.closeWindow = { [weak self] session in self?.close(session) }
        manager.chooseFiles = { session in
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.prompt = String(localized: "Attach")
            panel.begin { response in
                guard response == .OK else { return }
                let urls = panel.urls
                MainActor.assumeIsolated { session.attach(urls) }
            }
        }
    }

    func show(_ session: ComposeSession, manager: ComposeManager) {
        if let window = windows[session.id] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: ComposerWindowScene(session: session, manager: manager, theme: theme))
        let window = NSWindow(contentViewController: hosting)
        window.setContentSize(ComposerHostMetrics.windowSize)
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = ComposerHostMetrics.windowMinSize
        Self.style(window, theme: theme)
        window.title = session.title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        windows[session.id] = window
        hosts[session.id] = hosting
        managers[session.id] = manager
        window.makeKeyAndOrderFront(nil)
    }

    static func style(_ window: NSWindow, theme: ResolvedTheme) {
        window.applyThemeAppearance(theme)
        window.backgroundColor = theme.component.compose.bg.nsColor
    }

    /// On a zoom step the window grows or shrinks with the zoom, as the Settings window does, so the card keeps its
    /// layout and the Send bar stays in view; it keeps its top-left corner and stays on its screen.
    static func follow(_ window: NSWindow, from old: Double, to new: Double) {
        if old > 0, new != old {
            let minimum = window.contentRect(forFrameRect: NSRect(origin: .zero, size: ComposerHostMetrics.windowMinSize)).size
            WindowZoomFit.rescale(window, by: CGFloat(new / old), contentMinimum: minimum)
        }
        fitMinimum(window)
    }

    /// The minimum follows the app zoom; a window left smaller than the new minimum grows to it, keeping its top
    /// edge, as far as the screen allows.
    static func fitMinimum(_ window: NSWindow) {
        let minimum = ComposerHostMetrics.windowMinSize
        window.minSize = minimum
        let content = window.contentRect(forFrameRect: NSRect(origin: .zero, size: minimum)).size
        WindowZoomFit.grow(window, toContentMinimum: content)
    }

    func close(_ session: ComposeSession) {
        guard let window = windows.removeValue(forKey: session.id) else { return }
        hosts[session.id] = nil
        managers[session.id] = nil
        window.delegate = nil
        window.close()
    }

    public func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key else { return }
        windows[id] = nil
        hosts[id] = nil
        let manager = managers.removeValue(forKey: id)
        if let session = manager?.sessions.first(where: { $0.id == id }) { manager?.close(session) }
    }
}

/// A pop-out composer window's content with the theme it draws. Its hosting controller gets a new theme on every
/// theme or zoom change, and the system text and control sizes follow the zoom as they do inside `themed(by:)`.
struct ComposerWindowScene: View {
    let session: ComposeSession
    let manager: ComposeManager
    var theme: ResolvedTheme

    var body: some View {
        ComposerWindowRoot(session: session, manager: manager)
            .environment(\.theme, theme)
            .appZoomDefaults()
    }
}

struct ComposerWindowRoot: View {
    let session: ComposeSession
    let manager: ComposeManager
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                ComposerCard(session: session, manager: manager, onClose: { manager.close(session) }) {
                    ComposerBody(session: session, manager: manager, theme: theme.tokens,
                                 focusOnAppear: session.mode != .new,
                                 placeholder: ComposerEditor.placeholder(for: session.mode),
                                 onClose: { manager.close(session) })
                        .frame(minHeight: ComposerHostMetrics.windowEditorMin(for: session), maxHeight: .infinity)
                }
                .floatsCompletions()
                .frame(maxWidth: .infinity)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .environment(\.composerReveal, ComposerReveal { _ in
                proxy.scrollTo(ComposerReveal.sendBarID, anchor: .bottom)
            })
        }
        .shortcutTipRoot()
        .background(theme.component.compose.bg.color)
        .environment(\.colorScheme, theme.appearance == .dark ? .dark : .light)
        .tint(theme.accentFill.color)
    }
}
