import AppKit

/// Window sizes on a zoom step. A window keeps its top-left corner and stays on its screen.
@MainActor
public enum WindowZoomFit {
    /// Grows the window, if it is smaller, to a content minimum that just grew with the zoom.
    public static func grow(_ window: NSWindow, toContentMinimum minimum: NSSize) {
        let content = window.contentRect(forFrameRect: window.frame).size
        guard content.width < minimum.width || content.height < minimum.height else { return }
        resize(window, toContent: NSSize(width: max(content.width, minimum.width),
                                         height: max(content.height, minimum.height)))
    }

    /// Scales the window's content by `ratio` (the new zoom over the old), never below the content minimum.
    public static func rescale(_ window: NSWindow, by ratio: CGFloat, contentMinimum minimum: NSSize) {
        guard ratio > 0, ratio.isFinite, ratio != 1 else { return }
        let content = window.contentRect(forFrameRect: window.frame).size
        resize(window, toContent: NSSize(width: max((content.width * ratio).rounded(), minimum.width),
                                         height: max((content.height * ratio).rounded(), minimum.height)))
    }

    static func resize(_ window: NSWindow, toContent size: NSSize) {
        let old = window.frame
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        // A window on no screen (off-screen, as in the renders) keeps its place and size as asked. Why not
        // `window.screen`: AppKit reports the main screen for a window that has not been shown or lies off every screen
        if let visible = screen(holding: old)?.visibleFrame {
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = min(max(old.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = max(old.maxY - frame.height, visible.minY)
        } else {
            frame.origin = NSPoint(x: old.minX, y: old.maxY - frame.height)
        }
        guard frame != old else { return }
        window.setFrame(frame, display: true)
    }

    /// The screen that shows most of `frame`, or nil when no screen shows any of it.
    static func screen(holding frame: NSRect, screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        func area(_ screen: NSScreen) -> CGFloat {
            let shared = screen.frame.intersection(frame)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        return screens.filter { area($0) > 0 }.max { area($0) < area($1) }
    }
}
