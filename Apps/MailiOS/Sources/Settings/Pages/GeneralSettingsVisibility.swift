import MailActions
import MailFeatures

/// Which Mac settings the phone pages leave out. Settings that only make sense with a menu bar, a Dock, global
/// shortcuts or a hardware keyboard are hidden here rather than shown disabled.
enum PhoneSettingsVisibility {
    /// Feature switches with no meaning on a phone.
    static let hiddenModules: Set<FeatureModuleID> = [
        .dockBadge, .launchAtLogin, .menuBarExtra, .globalHotkey, .services, .attachmentDragOut, .focusFilters,
        .ai, .instantReply, .review,
    ]

    /// General rows the phone does not offer: shortcut hints and their reset, hint on click, the menu bar and
    /// Dock rows, window zoom (Dynamic Type replaces it), the welcome tour and update check.
    static let hiddenGeneralRows = [
        "showShortcutHints", "hintOnClick", "resetHints", "menuBar", "dockBadge", "openAtLogin", "zoom", "welcomeTour",
        "updates",
    ]

    @MainActor static func featureRows(_ rows: [FeaturesSettingsModel.Row]) -> [FeaturesSettingsModel.Row] {
        FeaturesSettingsModel.visibleRows(rows.filter { !FeatureModuleID.startsAtOnce.contains($0.id) }, developer: false)
            .filter { !hiddenModules.contains($0.id) }
    }
}
