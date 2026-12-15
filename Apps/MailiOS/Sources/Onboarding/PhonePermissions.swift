import Contacts
import Foundation
import Observation
import UIKit
import UserNotifications

enum PhonePermission: String, CaseIterable, Identifiable, Sendable {
    case notifications, contacts, backgroundRefresh

    var id: String { rawValue }

    var title: String {
        switch self {
        case .notifications: "Notifications"
        case .contacts: "Contacts"
        case .backgroundRefresh: "Background refresh"
        }
    }

    var line: String {
        switch self {
        case .notifications: "Alerts for important mail and reminders."
        case .contacts: "Suggests names when you address mail."
        case .backgroundRefresh: "Keeps mail current while the app is closed."
        }
    }

    var symbol: String {
        switch self {
        case .notifications: "bell"
        case .contacts: "person.crop.circle"
        case .backgroundRefresh: "arrow.triangle.2.circlepath"
        }
    }

    /// Background refresh is a Settings switch; the app cannot ask for it.
    var canBeRequested: Bool { self != .backgroundRefresh }
}

enum PhonePermissionState: Equatable, Sendable {
    case notAsked, granted, denied
}

@MainActor
protocol PhonePermissionsPort: AnyObject {
    func state(_ permission: PhonePermission) async -> PhonePermissionState
    func request(_ permission: PhonePermission) async -> PhonePermissionState
    func openSettings()
}

@MainActor
final class SystemPhonePermissions: PhonePermissionsPort {
    func state(_ permission: PhonePermission) async -> PhonePermissionState {
        switch permission {
        case .notifications:
            switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
            case .notDetermined: return .notAsked
            case .authorized, .provisional, .ephemeral: return .granted
            default: return .denied
            }
        case .contacts:
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .notDetermined: return .notAsked
            case .authorized, .limited: return .granted
            default: return .denied
            }
        case .backgroundRefresh:
            return UIApplication.shared.backgroundRefreshStatus == .available ? .granted : .denied
        }
    }

    func request(_ permission: PhonePermission) async -> PhonePermissionState {
        switch permission {
        case .notifications:
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        case .contacts:
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        case .backgroundRefresh:
            break
        }
        return await state(permission)
    }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}

/// Rows for the permissions step. A denied or unavailable permission never blocks anything.
@MainActor @Observable
final class PhonePermissionsModel {
    struct Row: Identifiable, Equatable {
        let permission: PhonePermission
        let state: PhonePermissionState
        var id: String { permission.id }

        var actionTitle: String? {
            switch state {
            case .granted: nil
            case .notAsked: permission.canBeRequested ? "Allow" : "Open Settings"
            case .denied: "Open Settings"
            }
        }

        var statusText: String {
            switch state {
            case .granted: "On"
            case .notAsked: "Not asked"
            case .denied: "Off"
            }
        }
    }

    private(set) var states: [PhonePermission: PhonePermissionState] = [:]
    @ObservationIgnored private let port: any PhonePermissionsPort

    init(port: any PhonePermissionsPort) { self.port = port }

    var rows: [Row] {
        PhonePermission.allCases.map { Row(permission: $0, state: states[$0] ?? .notAsked) }
    }

    var blocksContinuing: Bool { false }

    func refresh() async {
        for permission in PhonePermission.allCases { states[permission] = await port.state(permission) }
    }

    func perform(_ row: Row) async {
        if row.state == .notAsked, row.permission.canBeRequested {
            states[row.permission] = await port.request(row.permission)
        } else if row.state != .granted {
            port.openSettings()
        }
    }
}
