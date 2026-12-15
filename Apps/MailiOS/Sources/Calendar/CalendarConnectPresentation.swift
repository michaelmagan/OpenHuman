import Foundation
import MailFeatures
import MailModel

/// What one account's calendar connection looks like on the phone: its status line, note and buttons.
/// Pure over the connection state so every case is testable without Google.
struct CalendarConnectRowState: Equatable {
    enum Phase: Equatable {
        case off, connecting, connected, readOnly, needsReconnect
    }

    static let reconnectText = String(localized: "Google stopped accepting calendar access. Connect again.")
    static let readOnlyText = String(localized: "This permission only lets Mail read your calendar. Turn it off and on again to create and change events.")
    static let signInText = String(localized: "Google asks for calendar access on its own. Your Gmail sign-in doesn't change.")

    let account: String
    let phase: Phase
    let problem: String?

    init(account: String, state: CalendarConnectionState?, isBusy: Bool = false, error: String? = nil) {
        self.account = account
        problem = error ?? state?.problem
        if isBusy {
            phase = .connecting
        } else {
            switch state?.status {
            case .connected?: phase = state?.canCreateEvents == true ? .connected : .readOnly
            case .needsReconnect?: phase = .needsReconnect
            case .disconnected?, nil: phase = .off
            }
        }
    }

    var isConnected: Bool { phase == .connected || phase == .readOnly }
    var canWrite: Bool { phase == .connected }

    var status: String {
        switch phase {
        case .off: String(localized: "Not connected")
        case .connecting: String(localized: "Waiting for Google…")
        case .connected: String(localized: "Connected")
        case .readOnly: String(localized: "Connected, read only")
        case .needsReconnect: String(localized: "Needs connecting again")
        }
    }

    /// The line under the status: the problem Google reported, else what the state means.
    var note: String? {
        if let problem, !problem.isEmpty { return problem }
        switch phase {
        case .needsReconnect: return Self.reconnectText
        case .readOnly: return Self.readOnlyText
        case .off, .connecting, .connected: return nil
        }
    }

    var connectTitle: String? {
        switch phase {
        case .off: String(localized: "Connect")
        case .needsReconnect: String(localized: "Reconnect")
        case .connecting, .connected, .readOnly: nil
        }
    }

    var canCancel: Bool { phase == .connecting }
    var canDisconnect: Bool { isConnected }

    /// True when accounts offer a calendar and none is connected, so the screen shows the connect card.
    static func needsConnection(_ rows: [CalendarConnectRowState]) -> Bool {
        !rows.isEmpty && !rows.contains(where: \.isConnected)
    }
}

/// What the calendar screen shows, from the connection and the window model's load state.
enum CalendarScreenState: Equatable {
    case unavailable
    case notConnected
    case loading
    case failed(String)
    case ready(isEmpty: Bool)

    static func resolve(hasWindow: Bool, needsConnection: Bool, load: CalendarWindowModel.LoadState,
                        hasEvents: Bool) -> CalendarScreenState {
        guard hasWindow else { return .unavailable }
        if needsConnection { return .notConnected }
        switch load {
        case .idle, .loading:
            return hasEvents ? .ready(isEmpty: false) : .loading
        case .failed(let message):
            return hasEvents ? .ready(isEmpty: false) : .failed(message)
        case .loaded:
            return .ready(isEmpty: !hasEvents)
        }
    }
}

extension CalendarSettingsModel {
    /// One row per account that can connect a calendar; the single connection of a build without per-account
    /// calendars is one row named after its account.
    var phoneRows: [CalendarConnectRowState] {
        if routesByAccount {
            return calendarInboxes.map {
                CalendarConnectRowState(account: $0.account.email, state: $0.state, isBusy: $0.isBusy,
                                        error: $0.errorMessage)
            }
        }
        guard canConnect else { return [] }
        return [CalendarConnectRowState(account: connection?.account ?? "", state: connection, isBusy: isConnecting,
                                        error: connectError)]
    }

    var needsPhoneConnection: Bool { CalendarConnectRowState.needsConnection(phoneRows) }
}
