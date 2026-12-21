import CoreGraphics
import MailFeatures

/// Sizes for the native window chrome. Content sizes (row heights, reader type) stay in the theme tokens. Lengths
/// follow the app zoom; opacities, hairlines and the Settings window's own size do not.
public enum NativeMetrics {
    public enum Text {
        public static var body: CGFloat { AppZoom.scaled(13) }
        public static var secondary: CGFloat { AppZoom.scaled(12) }
        public static var caption: CGFloat { AppZoom.scaled(11) }
    }

    public enum Toolbar {
        public static var symbolSize: CGFloat { AppZoom.scaled(15) }
        public static let maxSplitSegments = 6
    }

    public enum Banner {
        public static var height: CGFloat { AppZoom.scaled(32) }
        public static var topGap: CGFloat { AppZoom.scaled(8) }
        public static var paddingX: CGFloat { AppZoom.scaled(14) }
        /// The window-background fill under a floating capsule or card, so its text stays readable over the rows
        /// wherever the glass is thin or not drawn.
        public static let backingOpacity: Double = 0.85
    }

    public enum HintLine {
        public static var height: CGFloat { AppZoom.scaled(26) }
        public static var textSize: CGFloat { AppZoom.scaled(11) }
        public static var paddingX: CGFloat { AppZoom.scaled(12) }
        public static var itemGap: CGFloat { AppZoom.scaled(14) }
        public static var keyGap: CGFloat { AppZoom.scaled(4) }
    }

    public enum Keycap {
        public static var textSize: CGFloat { AppZoom.scaled(11) }
        public static var height: CGFloat { AppZoom.scaled(16) }
        public static var minWidth: CGFloat { AppZoom.scaled(16) }
        public static var paddingX: CGFloat { AppZoom.scaled(4) }
        public static var cornerRadius: CGFloat { AppZoom.scaled(4) }
        public static let strokeWidth: CGFloat = 1
    }

    public enum Sidebar {
        public static var minWidth: CGFloat { AppZoom.scaled(180) }
        public static var idealWidth: CGFloat { AppZoom.scaled(220) }
        public static var maxWidth: CGFloat { AppZoom.scaled(320) }
        /// The account picture beside each account's section title.
        public static var avatarSize: CGFloat { AppZoom.scaled(18) }
        public static var avatarTextSize: CGFloat { AppZoom.scaled(8) }
    }

    public enum List {
        public static var plateCornerRadius: CGFloat { AppZoom.scaled(6) }
        public static var plateInsetX: CGFloat { AppZoom.scaled(8) }
        public static var plateInsetY: CGFloat { AppZoom.scaled(1) }
        public static let selectedAlpha: CGFloat = 0.18
        public static let inactiveSelectedAlpha: CGFloat = 0.08
        public static let hoverAlpha: CGFloat = 0.05
        public static let checkedAlpha: CGFloat = 0.12
        public static var dateTextSize: CGFloat { AppZoom.scaled(12) }
        public static var unreadDotSize: CGFloat { AppZoom.scaled(8) }
    }

    public enum Tag {
        public static var textSize: CGFloat { AppZoom.scaled(11) }
        public static var height: CGFloat { AppZoom.scaled(18) }
        public static let fillOpacity: CGFloat = 0.14
        public static var paddingX: CGFloat { AppZoom.scaled(7) }
    }

    public enum Reader {
        public static var maxColumnWidth: CGFloat { AppZoom.scaled(720) }
        public static var subjectSize: CGFloat { AppZoom.scaled(22) }
        public static var metaSize: CGFloat { AppZoom.scaled(12) }
        public static var collapsedRowHeight: CGFloat { AppZoom.scaled(36) }
        public static var monogramSize: CGFloat { AppZoom.scaled(32) }
        public static var senderSize: CGFloat { AppZoom.scaled(13) }
    }

    public enum Search {
        public static var fieldWidth: CGFloat { AppZoom.scaled(260) }
        public static var focusedFieldWidth: CGFloat { AppZoom.scaled(420) }
        /// The suggestions panel under the field: its list column, the tips or contact column beside it, and the
        /// rows, which match a source list's.
        public static var panelListWidth: CGFloat { AppZoom.scaled(360) }
        public static var panelSideWidth: CGFloat { AppZoom.scaled(248) }
        public static var panelRowHeight: CGFloat { AppZoom.scaled(28) }
        public static var panelHeaderHeight: CGFloat { AppZoom.scaled(26) }
        public static var panelPadding: CGFloat { AppZoom.scaled(6) }
        public static var panelGap: CGFloat { AppZoom.scaled(6) }
        public static var panelWindowMargin: CGFloat { AppZoom.scaled(12) }
        public static var panelTipRowHeight: CGFloat { AppZoom.scaled(20) }
        public static var panelPlateInsetX: CGFloat { AppZoom.scaled(6) }
        public static var panelPlateRadius: CGFloat { AppZoom.scaled(6) }
    }

    public enum Settings {
        public static let minWidth: CGFloat = 800
        public static let minHeight: CGFloat = 560
        /// The height of a regular switch or pop-up button, so rows without a control line up with rows that have one.
        public static var rowMinHeight: CGFloat { AppZoom.scaled(22) }
        public static var compactRowMinHeight: CGFloat { AppZoom.scaled(16) }
    }

    /// AppKit buttons in the window chrome (reader header, find bar, row actions).
    public enum Controls {
        public static var iconPointSize: CGFloat { AppZoom.scaled(13) }
        /// The square an icon button keeps, so its bezel appearing on hover never moves its neighbours.
        public static var iconButtonSize: CGFloat { AppZoom.scaled(28) }
    }

    /// Floating AppKit capsules (new-messages pill, retry bar, link preview).
    public enum Pill {
        public static var height: CGFloat { AppZoom.scaled(28) }
        public static var paddingX: CGFloat { AppZoom.scaled(12) }
        public static var spacing: CGFloat { AppZoom.scaled(6) }
    }

    public enum Overlay {
        public static var cornerRadius: CGFloat { AppZoom.scaled(16) }
        public static var paletteWidth: CGFloat { AppZoom.scaled(640) }
        public static var paletteFieldTextSize: CGFloat { AppZoom.scaled(17) }
        public static var paletteRowHeight: CGFloat { AppZoom.scaled(40) }
    }
}
