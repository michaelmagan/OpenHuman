import Foundation
import MailModel
import OpenHumanCore

// Which settings follow the user across devices and which stay on one device.
// Every settings key the code defines has exactly one row here. A test scans the sources and fails on a key
// that has no row, so a new setting forces a decision about syncing it.

public enum SettingSyncClass: String, Sendable, Hashable, Codable {
    case synced
    case deviceLocal = "device-local"
}

public enum SettingSyncScope: String, Sendable, Hashable, Codable {
    // One value per user
    case global
    // One value per Google account; keyed across devices by account email, never by local row id
    case account
}

public enum SettingStorage: Sendable, Hashable {
    // The settings table of the mail store
    case mailStore
    // UserDefaults; `suite` is nil for the standard domain
    case userDefaults(suite: String?)
}

public enum SettingValueType: String, Sendable, Hashable, Codable {
    case bool, int, double, string, stringList
    // A Codable value stored as JSON text or data
    case json
}

public enum SettingMergeRule: String, Sendable, Hashable, Codable {
    // Last writer wins per field, ordered by the hybrid logical clock of OpenHumanCloudSync (HLC, CloudMerge).
    // One setting is one field; a delete is a tombstone with its own clock value.
    case lastWriterWinsPerField = "lww-hlc-field"
    // Never leaves the device
    case none
}

public enum DeviceLocalReason: String, Sendable, Hashable, Codable {
    case windowState
    case keymap
    case notificationPermission
    case aiRelated
    case aiModelState
    case semanticIndex
    case filePath
    case secret
    // Differs by hardware or operating system (Mac-only or iPhone-only controls)
    case platform
    // Local caches, progress, queues and bookkeeping
    case deviceState
    // Local storage and sync budgets
    case storageBudget
    // Per-device security choices
    case security
    case diagnostics
    // Read from the operating system, not set by the user in the app
    case system
}

public struct SettingRule: Sendable, Hashable {
    // Exact key, or a pattern with `*` for a key family built at run time (for example `notifications.newMail.*`)
    public let key: String
    public let storage: SettingStorage
    public let scope: SettingSyncScope
    public let type: SettingValueType
    public let syncClass: SettingSyncClass
    public let merge: SettingMergeRule
    public let reason: DeviceLocalReason?
    // True when the classification was a judgement call; revisit with the owner
    public let uncertain: Bool
    public let note: String?

    public var isSynced: Bool { syncClass == .synced }
    public var isPattern: Bool { key.contains("*") }

    func matches(_ candidate: String) -> Bool {
        guard isPattern else { return key == candidate }
        if key == candidate { return true }
        let pieces = key.components(separatedBy: "*").map(NSRegularExpression.escapedPattern(for:))
        return candidate.range(of: "^" + pieces.joined(separator: ".*") + "$", options: .regularExpression) != nil
    }
}

public enum SyncedSettings {
    // MARK: Table

    public static let rules: [SettingRule] = syncedRules + deviceLocalRules

    public static var syncedKeys: [String] { rules.filter(\.isSynced).map(\.key) }

    public static func rule(forKey key: String) -> SettingRule? {
        index[key] ?? rules.first { $0.isPattern && $0.matches(key) }
    }

    private static let index: [String: SettingRule] = {
        var result: [String: SettingRule] = [:]
        for rule in rules where !rule.isPattern { result[rule.key] = rule }
        return result
    }()

    // MARK: Record names

    // Name of the sync record for one setting: `global/<key>` or `account/<lowercased email>/<key>`.
    // Nil for a device-local key, or an account key without an email.
    public static func recordName(for rule: SettingRule, accountEmail: String? = nil) -> String? {
        guard rule.isSynced, !rule.isPattern else { return nil }
        switch rule.scope {
        case .global:
            return "global/\(rule.key)"
        case .account:
            guard let email = accountEmail?.trimmingCharacters(in: .whitespaces).lowercased(), !email.isEmpty else { return nil }
            return "account/\(email)/\(rule.key)"
        }
    }

    public struct ParsedRecordName: Sendable, Hashable {
        public let scope: SettingSyncScope
        public let accountEmail: String?
        public let key: String
    }

    public static func parseRecordName(_ name: String) -> ParsedRecordName? {
        if name.hasPrefix("global/") {
            let key = String(name.dropFirst("global/".count))
            return key.isEmpty ? nil : ParsedRecordName(scope: .global, accountEmail: nil, key: key)
        }
        guard name.hasPrefix("account/") else { return nil }
        let rest = name.dropFirst("account/".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let email = String(rest[..<slash])
        let key = String(rest[rest.index(after: slash)...])
        return email.isEmpty || key.isEmpty ? nil : ParsedRecordName(scope: .account, accountEmail: email, key: key)
    }

    // MARK: Synced keys

    private static func sync(_ key: String, _ type: SettingValueType, scope: SettingSyncScope = .global,
                             storage: SettingStorage = .mailStore, uncertain: Bool = false,
                             note: String? = nil) -> SettingRule {
        SettingRule(key: key, storage: storage, scope: scope, type: type, syncClass: .synced,
                    merge: .lastWriterWinsPerField, reason: nil, uncertain: uncertain, note: note)
    }

    private static func local(_ key: String, _ type: SettingValueType, _ reason: DeviceLocalReason,
                              scope: SettingSyncScope = .global, storage: SettingStorage = .mailStore,
                              uncertain: Bool = false, note: String? = nil) -> SettingRule {
        SettingRule(key: key, storage: storage, scope: scope, type: type, syncClass: .deviceLocal,
                    merge: .none, reason: reason, uncertain: uncertain, note: note)
    }

    private static let defaults = SettingStorage.userDefaults(suite: nil)
    private static let aiSuite = SettingStorage.userDefaults(suite: "dev.openhuman.mail.ai")

    // Values that name a split must travel as the split's sync id, not its local id
    private static let splitRefs = "Values name splits; the adapter maps local ids to split sync ids"

    public static let syncedRules: [SettingRule] = [
        // Sending
        sync("undo_send_seconds", .int),
        sync("send.mark_done", .bool),
        sync("write_mode.confirm_every_send", .bool),
        sync("compose.signature_on_replies", .bool),
        sync("compose.show_format_bar", .bool),
        sync("compose.default_from", .string, scope: .account),
        sync("compose.reply_from", .json, scope: .account),
        sync("compose.pasted_image_size", .string, storage: defaults),
        sync("compose.auto_lists", .bool, storage: defaults),
        // Inbox, snooze and reminders
        sync("snooze_mark_unread", .bool),
        sync("scheduler.snooze.enabled", .bool),
        sync("scheduler.send_later.enabled", .bool),
        sync("scheduler.reminders.enabled", .bool),
        sync("reminders.default_time", .int),
        sync("reminders.weekdays_only", .bool),
        sync("reminders.auto_external.enabled", .bool),
        sync("reminders.auto_external.days", .int),
        sync("reminders.auto_external.hour", .int),
        sync("reminders.auto_external.weekdays_only", .bool),
        sync("ui.tab_counts", .string),
        sync("ui.account_counts", .string),
        sync("ui.all_inboxes", .bool),
        sync("ui.move_to_superset", .bool),
        sync("ui.show_pending_sync", .bool),
        sync("unsubscribe.offerCleanup", .bool, storage: defaults),
        sync("hygiene.suggest.enabled", .bool),
        sync("hygiene.suggest.inbox_threshold", .int),
        sync("hygiene.suggest.age_days", .int),
        // Splits, importance, block and VIP
        sync("split.hide_when_empty", .stringList, scope: .account, note: splitRefs),
        sync("split.also_show_in_inbox", .stringList, scope: .account, note: splitRefs),
        sync("importance.vip.suggest", .bool),
        sync("importance.vip.senders", .stringList, scope: .account),
        sync("importance.vip.declined", .stringList, scope: .account),
        sync("block.rules", .json, scope: .account),
        sync("block.default_disposition", .json),
        // Reading and search
        sync("remote_images", .json, scope: .account),
        sync("remote_images.allowed_senders", .stringList, scope: .account),
        sync("reader.color_overrides", .json, scope: .account),
        sync("search.saved", .json, scope: .account),
        // Superhuman import preferences
        sync("labels.superhuman.hide", .bool),
        sync("superhuman_reminders.hide", .bool),
        sync("superhuman_reminders.senders", .stringList),
        sync("superhuman_reminders.archive_in_gmail", .bool),
        // Calendar
        sync("calendar.workday_start_hour", .int),
        sync("calendar.workday_end_hour", .int),
        sync("calendar.buffer_minutes", .int),
        sync("calendar.accepted_hold_kind", .string),
        sync("calendar.scheduling_link", .string),
        sync("calendar.suggest_reply_times", .bool),
        sync("calendar.offer_moves", .bool),
        sync("calendar.availability_zones", .stringList),
        sync("calendar.availability_minutes", .int),
        sync("calendar.availability_days", .int),
        sync("calendar.availability_ranges", .bool),
        sync("calendar.availability_ignore_conflicts", .bool),
        sync("calendar.add_meet_link", .bool),
        sync("calendar.show_all_calendars", .bool),
        sync("calendar.second_time_zone", .string),
        sync("calendar.hidden_calendars", .stringList),
        sync("calendar.confirm_moves", .bool),
        // Appearance: the theme record holds mode, theme ids, accent, density, fonts and reader text size
        sync("dev.openhuman.mail.theme.preferences", .json, storage: defaults, uncertain: true,
             note: "A theme id missing on the receiving device falls back to its default when applied"),
    ]

    // MARK: Device-local keys

    public static let deviceLocalRules: [SettingRule] = deviceLocalCommonRules + developerRules

    // A developer launch switch: its name must not be in a Release binary (check-release.sh scans for it)
    #if DEBUG || OH_DEV_TOOLS
    private static let developerRules: [SettingRule] = [
        local("-FakeGmailNotifications", .bool, .diagnostics, storage: defaults),
    ]
    #else
    private static let developerRules: [SettingRule] = []
    #endif

    private static let deviceLocalCommonRules: [SettingRule] = [
        // Account choice and sync budgets
        local("default_account", .string, .deviceState, uncertain: true, note: "Holds a local account id"),
        local("body_horizon_days", .int, .storageBudget),
        local("metadata_horizon_days", .int, .storageBudget),
        local("poll_interval_seconds", .int, .storageBudget),
        local("sync.body_max_messages", .int, .storageBudget),
        local("sync.download_bodies", .bool, .storageBudget),
        local("sync.request_at", .int, .deviceState),
        local("spotlight.index_subjects", .bool, .platform),
        // Safety switches of the command line tool
        local("cli.readonly_default", .bool, .security),
        local("cli.allowed_commands", .stringList, .security),
        // Credentials and sign-in
        local("oauth.client_key", .string, .secret),
        local("calendar.client_key", .string, .secret),
        local("calendar.requested_scopes", .stringList, .secret),
        local("keychain.prompts_explained", .bool, .deviceState),
        // Window, tips and shortcut learning
        local("calendar.window_view", .json, .windowState),
        local("calendar.tips_shown", .stringList, .deviceState),
        local("ui.show_shortcut_hints", .bool, .platform),
        local("ui.hint_on_click", .bool, .platform),
        local("ui.shortcut_learning", .json, .platform),
        local("ui.sidebar.hidden", .stringList, .platform, uncertain: true, note: "Sidebar entries differ on iPhone"),
        local("settings.lastPage", .string, .windowState, storage: defaults),
        local("dev.openhuman.mail.navigation.*", .json, .windowState, storage: defaults),
        local("onboarding.progress.v1", .json, .deviceState, storage: defaults),
        local("phone.onboarding.v1", .json, .deviceState, storage: defaults),
        local("onboarding.calendar_skipped", .bool, .deviceState, scope: .account),
        local("dev.openhuman.mail.reader.textZoom", .double, .platform, storage: defaults),
        // Shortcuts and recents
        local("dev.openhuman.mail.keymap.v1", .json, .keymap, storage: defaults),
        local("dev.openhuman.mail.palette.recents.v1", .json, .deviceState, storage: defaults),
        local("dev.openhuman.mail.search.recents.v1", .json, .deviceState, storage: defaults, uncertain: true,
             note: "Search history; syncing it may be wanted"),
        local("dev.openhuman.mail.search.ranking.v1", .json, .deviceState, storage: defaults, uncertain: true,
             note: "Learned ranking weights"),
        // Compose text input follows each device's system text settings
        local("compose.spelling.autocorrect", .string, .system, storage: defaults),
        local("compose.spelling.continuous", .bool, .system, storage: defaults),
        local("compose.spelling.grammar", .bool, .system, storage: defaults),
        local("compose.spelling.textReplacement", .string, .system, storage: defaults),
        local("compose.spelling.smartPunctuation", .string, .system, storage: defaults),
        local("compose.allow_writing_tools", .bool, .aiRelated, storage: defaults),
        local("compose.pending_send_done", .json, .deviceState),
        local("compose.pending_send_reminders", .json, .deviceState),
        local("compose.from_by_thread", .json, .deviceState, scope: .account, uncertain: true,
              note: "Per-thread sender memory; accumulates"),
        // Notifications, menu bar and system integration
        local("notifications.hidePreviews", .bool, .notificationPermission, storage: defaults, uncertain: true),
        local("notifications.snoozeReturned", .bool, .notificationPermission, storage: defaults),
        local("notifications.agentDrafts", .bool, .notificationPermission, storage: defaults),
        local("notifications.newMail.*", .bool, .notificationPermission, scope: .account, storage: defaults),
        local("notifications.newMailMode.*", .string, .notificationPermission, scope: .account, storage: defaults),
        local("dockBadge.source", .string, .platform, storage: defaults),
        local("menuBar.count", .string, .platform, storage: defaults),
        local("globalHotkey.binding", .string, .keymap, storage: defaults),
        local("feature.*.enabled", .bool, .platform, storage: defaults, uncertain: true,
              note: "Feature module switches; some may be worth syncing"),
        local("intents.shareSubjects", .bool, .security, storage: defaults),
        local("intents.allowMailChanges", .bool, .security, storage: defaults),
        local("intents.askBeforeChanges", .bool, .security, storage: defaults),
        local("focus.filter.current", .json, .system, storage: defaults),
        local("focus.filter.held", .json, .system, storage: defaults),
        local("focus.filter.ignored", .string, .system, storage: defaults),
        local("spotlight.indexedIDs.*", .stringList, .semanticIndex, scope: .account, storage: defaults),
        local("signin.browser.*", .string, .deviceState, storage: defaults),
        local("AppleActionOnDoubleClick", .string, .system, storage: defaults),
        local("NativeFeatures", .string, .diagnostics, storage: defaults),
        local("NativeListSelection", .string, .diagnostics, storage: defaults),
        local("privacy.appLock", .bool, .security, storage: defaults),
        local("privacy.appLock.delay", .int, .security, storage: defaults),
        local("inbox.swipe.leading", .string, .platform, storage: defaults),
        local("inbox.swipe.trailing", .string, .platform, storage: defaults),
        local("calendar.phoneLayout", .string, .platform, storage: defaults),
        local("appearance.open_icon_while_running", .bool, .platform, storage: defaults),
        // Diagnostics
        local("devFeedback.enabled", .bool, .diagnostics, storage: defaults),
        local("feedback.taildropTarget", .string, .diagnostics, storage: defaults),
        local("developerOptions.enabled", .bool, .diagnostics, storage: defaults),
        local("developerOptions.sendToDevice", .bool, .diagnostics, storage: defaults),
        local("developerOptions.debuggingTools", .bool, .diagnostics, storage: defaults),
        // Mail bookkeeping and learned state
        local("split.events_rescan_at", .int, .deviceState, scope: .account),
        local("hygiene.last_bulk_archive", .json, .deviceState),
        local("hygiene.suggest.state", .json, .deviceState),
        local("hygiene.suggest.overrides", .json, .deviceState),
        local("reminders.follow_up_checks", .json, .deviceState, scope: .account),
        local("reminders.returned", .json, .deviceState, scope: .account),
        local("superhuman_reminders.since", .int, .deviceState),
        local("superhuman_reminders.backlog_imported", .bool, .deviceState),
        local("superhuman_reminders.converted", .stringList, .deviceState, scope: .account),
        local("superhuman_reminders.returned", .json, .deviceState, scope: .account),
        local("superhuman_reminders.dismissed", .stringList, .deviceState, scope: .account),
        local("labels.superhuman.mapping", .json, .deviceState, uncertain: true, note: "Label ids are per account"),
        local("labels.superhuman.agreement", .json, .deviceState),
        local("block.checked_through", .int, .deviceState),
        // Reminder, scheduled-send and sync bookkeeping that arrived with the Remind me merge
        local("notifications.remindersUnified", .bool, .deviceState, storage: defaults),
        local("reminders.label_migration", .json, .deviceState, scope: .account),
        local("reminders.label_migration.done", .bool, .deviceState, scope: .account),
        local("scheduled_send_holds", .json, .deviceState, scope: .account),
        local("send", .json, .deviceState),
        local("send_later.held_open", .json, .deviceState),
        local("sync.failed_items", .json, .deviceState, scope: .account),
        local("sync.retired_items", .json, .deviceState, scope: .account),
        // Importance learning and classification (AI-related)
        local("importance.learn_from_actions", .bool, .aiRelated),
        local("importance.learn_seed_superhuman", .bool, .aiRelated),
        local("importance.sends_to_gmail", .bool, .aiRelated, uncertain: true, note: "Not AI itself; follows the classifier"),
        local("classification.teach_from_corrections", .bool, .aiRelated),
        local("classification.suggest_rules", .bool, .aiRelated),
        local("classification.decision_log.enabled", .bool, .aiRelated),
        local("classification.decision_log.max_rows", .int, .aiRelated),
        local("classification.decision_log.max_days", .int, .aiRelated),
        local("classification.keep_input_text", .bool, .aiRelated),
        local("classification.rules.history_limit", .int, .aiRelated),
        local("classification.key_salt", .string, .secret),
        local("inbox.auto_labels.enabled", .bool, .aiRelated, uncertain: true, note: "Labels come from the classifier"),
        local("inbox.auto_labels.apply_to_gmail", .bool, .aiRelated, uncertain: true),
        local("inbox.auto_labels.show_in_gmail", .bool, .aiRelated, uncertain: true),
        local("inbox.auto_labels.since", .double, .aiRelated),
        local("ai.summarize_every_conversation", .bool, .aiRelated),
        local("reminders.auto_external.ai_detected", .bool, .aiRelated),
        local("settings.v1", .json, .aiRelated, storage: aiSuite),
    ]
}

extension SyncedSettings {
    // Keys that `SettingsBundle` (settings export and import) already carries. All are synced here, and the
    // value encoding is the bundle's, so an adapter and the file transfer agree on one representation.
    public static let settingsBundleKeys: Set<String> = [
        "undo_send_seconds", "snooze_mark_unread", "scheduler.snooze.enabled", "scheduler.send_later.enabled",
        "scheduler.reminders.enabled", "remote_images", "remote_images.allowed_senders", "compose.default_from",
        "compose.reply_from", "search.saved",
    ]
}

// Maps local account ids to the Google account email that identifies the account on every device,
// as `SettingsBundle` does (emails matched case-insensitively)
public struct SyncedAccountDirectory: Sendable {
    private let emailByID: [AccountID: String]
    private let idByEmail: [String: AccountID]

    public init(accounts: [Account]) {
        emailByID = Dictionary(accounts.map { ($0.id, $0.email.lowercased()) }, uniquingKeysWith: { first, _ in first })
        idByEmail = Dictionary(accounts.map { ($0.email.lowercased(), $0.id) }, uniquingKeysWith: { first, _ in first })
    }

    public func email(for account: AccountID) -> String? { emailByID[account] }

    public func account(forEmail email: String) -> AccountID? { idByEmail[email.lowercased()] }

    public func recordName(for rule: SettingRule, account: AccountID?) -> String? {
        SyncedSettings.recordName(for: rule, accountEmail: account.flatMap { emailByID[$0] })
    }
}
