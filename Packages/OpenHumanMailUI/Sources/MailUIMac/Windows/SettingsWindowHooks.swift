import AppKit
import SwiftUI

/// Put behind the Settings window's content: makes the window resizable. The system keeps its Settings window at a
/// fixed size; resizable, it can show more of a long page, and it reopens at the size it was left at. Pass the app
/// zoom: on each zoom step the window grows or shrinks with it, within the screen and never below `minimum`.
public struct SettingsWindowHook: NSViewRepresentable {
    let zoom: Double
    let minimum: NSSize

    public init(zoom: Double = 1, minimum: NSSize = .zero) {
        self.zoom = zoom
        self.minimum = minimum
    }

    public func makeNSView(context: Context) -> SettingsWindowHookView {
        SettingsWindowHookView(zoom: zoom)
    }

    public func updateNSView(_ view: SettingsWindowHookView, context: Context) {
        view.follow(zoom: zoom, minimum: minimum)
        view.applyToWindow()
    }
}

public final class SettingsWindowHookView: NSView {
    private var zoom: Double

    init(zoom: Double = 1) {
        self.zoom = zoom
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyToWindow()
    }

    func follow(zoom next: Double, minimum: NSSize) {
        guard next != zoom else { return }
        let ratio = CGFloat(next / zoom)
        zoom = next
        guard let window else { return }
        WindowZoomFit.rescale(window, by: ratio, contentMinimum: minimum)
    }

    func applyToWindow() {
        guard let window else { return }
        SettingsWindowHooks.configure(window)
        // Why: the scene sets the window's style after its content is attached, which takes the first change back
        DispatchQueue.main.async { [weak self] in
            if let window = self?.window { SettingsWindowHooks.configure(window) }
        }
    }
}

@MainActor
public enum SettingsWindowHooks {
    public static func configure(_ window: NSWindow) {
        if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
    }
}
