import CoreGraphics
import MailFeatures
import SwiftUI

extension Font {
    /// The system font at `size` points of actual size, at the app zoom. Read it in a view's body, so a zoom change
    /// draws the view again.
    public static func zoomedSystem(size: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil) -> Font {
        .system(size: AppZoom.scaled(size), weight: weight, design: design)
    }

    /// A text style at the app zoom. At actual size it is the text style itself, so iOS keeps Dynamic Type. On the
    /// Mac at another zoom it is the style's Mac point size and weight, scaled.
    public static func zoomed(_ style: Font.TextStyle) -> Font {
        #if os(macOS)
        let zoom = AppZoom.shared.factor
        guard zoom != 1 else { return textStyle(style) }
        let metrics = macMetrics(style)
        return .system(size: AppZoom.scaled(metrics.size), weight: metrics.weight)
        #else
        return textStyle(style)
        #endif
    }

    static func textStyle(_ style: Font.TextStyle) -> Font {
        switch style {
        case .largeTitle: .largeTitle
        case .title: .title
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption
        case .caption2: .caption2
        default: .body
        }
    }

    /// The Mac's own sizes for each text style at actual size.
    static func macMetrics(_ style: Font.TextStyle) -> (size: CGFloat, weight: Font.Weight) {
        switch style {
        case .largeTitle: (26, .regular)
        case .title: (22, .regular)
        case .title2: (17, .regular)
        case .title3: (15, .regular)
        case .headline: (13, .bold)
        case .subheadline: (11, .regular)
        case .callout: (12, .regular)
        case .footnote: (10, .regular)
        case .caption: (10, .regular)
        case .caption2: (10, .regular)
        default: (13, .regular)
        }
    }
}

extension View {
    /// A native control size chosen for actual size, stepped with the app zoom as the default size is. Native controls
    /// ignore the zoomed font, so a fixed `.controlSize` would keep them at actual size.
    public func zoomedControlSize(_ size: ControlSize) -> some View {
        controlSize(ZoomedSystemDefaults.controlSize(size, zoom: AppZoom.shared.factor))
    }

    /// For SwiftUI hosted in its own window or panel, outside `themed(by:)`: text and native controls that take the
    /// system's default size follow the app zoom, and the view is drawn again when the zoom changes.
    public func appZoomDefaults() -> some View {
        modifier(AppZoomDefaults())
    }
}

struct AppZoomDefaults: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(ZoomedSystemDefaults(zoom: AppZoom.shared.factor))
    }
}
