import CoreGraphics
import MailFeatures

public enum ShellMetrics {
    public static let trafficLightInset: CGFloat = 84
    public static var avatarSize: CGFloat { AppZoom.scaled(22) }
    public static var avatarGap: CGFloat { AppZoom.scaled(6) }
    public static var avatarDot: CGFloat { AppZoom.scaled(6) }
    public static var tabHitPadding: CGFloat { AppZoom.scaled(6) }
    public static var tabHeight: CGFloat { AppZoom.scaled(32) }
    public static var toolbarIconSize: CGFloat { AppZoom.scaled(15) }
    public static var toolbarControlHeight: CGFloat { AppZoom.scaled(28) }
    public static var smallIconSize: CGFloat { AppZoom.scaled(13) }
    public static var composePaddingX: CGFloat { AppZoom.scaled(10) }
    public static var rowIconSize: CGFloat { AppZoom.scaled(14) }
    public static var statusIconSize: CGFloat { AppZoom.scaled(12) }
    public static let narrowHintCount = 2
}
