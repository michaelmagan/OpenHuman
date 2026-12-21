import AppKit
import MailFeatures

/// ⌘= zooms in from every window, as in a browser. The View menu shows Zoom In as ⌘+ (⇧⌘=), which AppKit matches
/// only with Shift held. In the main window the key router answers ⌘= itself, so this monitor leaves that window's
/// keys alone and one press is always one step.
@MainActor
public enum AppZoomKeys {
    private static var monitor: Any?
    private static let routedWindows = NSHashTable<NSWindow>.weakObjects()

    public static func install(zoom: AppZoom = .shared) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let consumed = MainActor.assumeIsolated { handle(event, zoom: zoom) }
            return consumed ? nil : event
        }
    }

    /// A window whose key router answers the zoom keys.
    public static func routes(_ window: NSWindow) { routedWindows.add(window) }
    public static func stopRouting(_ window: NSWindow) { routedWindows.remove(window) }

    static func isZoomInEquals(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
            && event.charactersIgnoringModifiers == "="
    }

    static func handle(_ event: NSEvent, zoom: AppZoom) -> Bool {
        guard isZoomInEquals(event) else { return false }
        let window = event.window ?? NSApp.keyWindow
        if let window, routedWindows.contains(window) { return false }
        guard !KeyRouter.hasMarkedText(window?.firstResponder) else { return false }
        zoom.zoomIn()
        return true
    }
}
