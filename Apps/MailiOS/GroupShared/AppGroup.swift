import Foundation

/// The App Group the app, the share extension and the widgets use to hand data to each other.
/// Its identifier is `group.<bundle id prefix>.mail`; each target's Info.plist carries it as `OHAppGroupID`.
enum AppGroup {
    static let infoKey = "OHAppGroupID"
    static let fallbackIdentifier = "group.dev.openhuman.mail"

    static func identifier(bundle: Bundle = .main) -> String {
        guard let value = bundle.object(forInfoDictionaryKey: infoKey) as? String,
              !value.isEmpty, !value.contains("$(") else { return fallbackIdentifier }
        return value
    }

    static func containerURL(identifier: String = AppGroup.identifier()) -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }
}

/// Files in the App Group stay unreadable only until the first unlock after a restart, so that a widget can
/// refresh while the phone is locked and an extension can write while the app is not running.
enum SharedFileProtection {
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    static var attributes: [FileAttributeKey: Any] { [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication] }
}
