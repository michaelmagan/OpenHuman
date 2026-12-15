import SwiftUI

/// The pages of the phone settings list, in display order within `Grouping`. A page is one view in
/// `Settings/Pages/`; adding a page is a case here and a line in `destination`.
enum SettingsPage: String, CaseIterable, Hashable, Identifiable {
    case accounts, general, appearance, notifications
    case inboxSplits, sidebar, importance, blocked, vip, cleanup, labels, snippets, search, calendar
    case privacy, icloud, advanced

    var id: String { rawValue }

    enum Grouping: CaseIterable {
        case account, mail, data

        var pages: [SettingsPage] {
            switch self {
            case .account: [.accounts, .general, .appearance, .notifications]
            case .mail: [.inboxSplits, .sidebar, .importance, .blocked, .vip, .cleanup, .labels, .snippets, .search, .calendar]
            case .data: [.privacy, .icloud, .advanced]
            }
        }
    }

    var title: String {
        switch self {
        case .accounts: "Accounts"
        case .general: "General"
        case .appearance: "Appearance"
        case .notifications: "Notifications"
        case .inboxSplits: "Inbox and splits"
        case .sidebar: "Mailboxes"
        case .importance: "Importance"
        case .blocked: "Blocked senders"
        case .vip: "VIPs"
        case .cleanup: "Cleanup"
        case .labels: "Labels"
        case .snippets: "Snippets"
        case .search: "Search"
        case .calendar: "Calendar"
        case .privacy: "Privacy"
        case .icloud: "iCloud sync"
        case .advanced: "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .accounts: "person.crop.circle"
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .notifications: "bell"
        case .inboxSplits: "tray.2"
        case .sidebar: "sidebar.left"
        case .importance: "exclamationmark.bubble"
        case .blocked: "nosign"
        case .vip: "star"
        case .cleanup: "archivebox"
        case .labels: "tag"
        case .snippets: "text.badge.plus"
        case .search: "magnifyingglass"
        case .calendar: "calendar"
        case .privacy: "hand.raised"
        case .icloud: "icloud"
        case .advanced: "wrench.and.screwdriver"
        }
    }

    @MainActor @ViewBuilder
    func destination(phone: PhoneMail) -> some View {
        switch self {
        case .accounts: AccountsSettingsPage(phone: phone)
        case .general: GeneralSettingsPage(phone: phone)
        case .appearance: AppearanceSettingsPage(phone: phone)
        case .notifications: NotificationsSettingsPage(phone: phone)
        case .inboxSplits: InboxSplitsSettingsPage(phone: phone)
        case .sidebar: InboxSidebarSettingsPage(phone: phone)
        case .importance: ImportanceSettingsPage(phone: phone)
        case .blocked: InboxBlockedSettingsPage(phone: phone)
        case .vip: InboxVIPSettingsPage(phone: phone)
        case .cleanup: InboxCleanupSettingsPage(phone: phone)
        case .labels: InboxLabelsSettingsPage(phone: phone)
        case .snippets: SnippetsSettingsPage(phone: phone)
        case .search: InboxSearchSettingsPage(phone: phone)
        case .calendar: CalendarSettingsPhonePage(phone: phone)
        case .privacy: PrivacySettingsPage(phone: phone)
        case .icloud: ICloudSettingsPage(phone: phone)
        case .advanced: AdvancedSettingsPage(phone: phone)
        }
    }
}
