import MailFeatures
import MailTheme
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

enum OverlayMetrics {
    static var paletteListMaxHeight: CGFloat { AppZoom.scaled(420) }
    static var windowMargin: CGFloat { AppZoom.scaled(96) }
    static var rowIconSize: CGFloat { AppZoom.scaled(16) }
    static var rowIconX: CGFloat { AppZoom.scaled(16) }
    static var cursorInset: CGFloat { AppZoom.scaled(4) }
    static var labelPickerWidth: CGFloat { AppZoom.scaled(400) }
    static let timePickerWidth: CGFloat = 420
    static var shortcutHelpWidth: CGFloat { AppZoom.scaled(880) }
    static var paletteTop: CGFloat { AppZoom.scaled(96) }
    static let paletteTopRatio: CGFloat = 0.22
    static var pickerTop: CGFloat { AppZoom.scaled(120) }
    static var pickerInputHeight: CGFloat { AppZoom.scaled(52) }
    static var footerHeight: CGFloat { AppZoom.scaled(32) }

    /// Content starts this far from the panel's edge: the field, headers, row text and the footer line up.
    static var panelInsetX: CGFloat { AppZoom.scaled(16) }
    static var plateInsetX: CGFloat { AppZoom.scaled(6) }
    static let rowPaddingX: CGFloat = panelInsetX - plateInsetX
    static var plateRadius: CGFloat { AppZoom.scaled(8) }
    static var rowHeight: CGFloat { AppZoom.scaled(32) }
    static var paletteRowHeight: CGFloat { NativeMetrics.Overlay.paletteRowHeight }
    static var headerHeight: CGFloat { AppZoom.scaled(28) }
    static var sectionHeaderHeight: CGFloat { AppZoom.scaled(26) }
    static var sectionHeaderBottom: CGFloat { AppZoom.scaled(4) }
    static var listPaddingY: CGFloat { AppZoom.scaled(6) }
    static var symbolColumn: CGFloat { AppZoom.scaled(24) }
    static var rowSymbolSize: CGFloat { AppZoom.scaled(14) }
    static var rowSpacing: CGFloat { AppZoom.scaled(8) }
    static var fieldSpacing: CGFloat { AppZoom.scaled(8) }
    static var scopeMaxWidth: CGFloat { AppZoom.scaled(220) }
    static var footerSpacing: CGFloat { AppZoom.scaled(14) }
    static var footerKeyGap: CGFloat { AppZoom.scaled(4) }
    static var footerPaddingY: CGFloat { AppZoom.scaled(8) }
    static var hintColumn: CGFloat { AppZoom.scaled(20) }
    static var labelDotSize: CGFloat { AppZoom.scaled(8) }
    static let timeFieldWidth: CGFloat = 96
    static let materialShadowOpacity: Double = 0.18
    static var materialShadowRadius: CGFloat { AppZoom.scaled(18) }
    static var materialShadowY: CGFloat { AppZoom.scaled(8) }

    #if canImport(AppKit)
    @MainActor private static var fieldLineHeights: [TypeStyle: CGFloat] = [:]

    @MainActor static func fieldLineHeight(_ style: TypeStyle) -> CGFloat {
        if let height = fieldLineHeights[style] { return height }
        let field = NSTextField(string: "Ag")
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.font = style.fieldFont
        let height = ceil(field.intrinsicContentSize.height)
        fieldLineHeights[style] = height
        return height
    }
    #endif
}

#if canImport(AppKit)
private extension TypeStyle {
    var fieldFont: NSFont {
        let weight: NSFont.Weight = switch swiftUIWeight {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        let design: NSFontDescriptor.SystemDesign? = switch family {
        case .system, .named: nil
        case .systemSerif: .serif
        case .systemRounded: .rounded
        case .systemMono: .monospaced
        }
        if case .named(let name) = family { return NSFont(name: name, size: size) ?? system }
        if let design, let descriptor = system.fontDescriptor.withDesign(design),
           let designed = NSFont(descriptor: descriptor, size: size) {
            return designed
        }
        return system
    }
}
#endif

extension View {
    @MainActor func overlayInputLine(_ style: TypeStyle) -> some View {
        #if canImport(AppKit)
        frame(height: OverlayMetrics.fieldLineHeight(style))
        #else
        fixedSize(horizontal: false, vertical: true)
        #endif
    }
}

extension EnvironmentValues {
    @Entry var overlaySheet: Bool = false
}

/// A keycap beside a row or field that already names its action, so it is hidden from accessibility. It draws as
/// `NativeKeycap`.
struct KeycapView: View {
    let text: String

    var body: some View {
        NativeKeycap(text)
            .accessibilityHidden(true)
    }
}

struct KeycapRow: View {
    let keycaps: [String]
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: keycaps.count > 1 ? 6 : 2) {
            ForEach(Array(keycaps.enumerated()), id: \.offset) { _, cap in KeycapView(text: cap) }
        }
    }
}

struct CursorRowBackground: View {
    let isCursor: Bool
    @Environment(\.theme) private var theme
    @Environment(\.overlaySheet) private var onSheet

    var body: some View {
        if isCursor, onSheet {
            let palette = theme.component.palette
            RoundedRectangle(cornerRadius: palette.cursorInset > 0 ? theme.radiusMD : 0)
                .fill(palette.band.color)
                .padding(.horizontal, palette.cursorInset)
        } else if isCursor {
            RoundedRectangle(cornerRadius: theme.radiusMD)
                .fill(theme.bgRowSelected.color)
                .overlay(alignment: .leading) {
                    Capsule().fill(theme.component.row.cursorBar.color).frame(width: theme.component.row.cursorBarWidth)
                        .padding(.vertical, AppZoom.scaled(6))
                }
                .padding(.horizontal, OverlayMetrics.cursorInset)
        }
    }
}

extension View {
    func overlayKeys(up: @escaping () -> Void, down: @escaping () -> Void, escape: @escaping () -> Void) -> some View {
        onKeyPress(.upArrow) { up(); return .handled }
            .onKeyPress(.downArrow) { down(); return .handled }
            .onKeyPress(.escape) { escape(); return .handled }
    }
}
