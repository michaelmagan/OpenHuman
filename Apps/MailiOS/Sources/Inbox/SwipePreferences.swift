import Foundation
import MailActions
import Observation
import SwiftUI

/// What a row does when swiped. The two directions are chosen separately and kept on this iPhone.
enum SwipeChoice: String, CaseIterable, Identifiable {
    case done, remind, trash, star, read, move

    var id: String { rawValue }

    /// Reads a saved choice. Snooze became part of Remind me, so a saved "snooze" (or "reminder") opens Remind me.
    init?(stored: String) {
        switch stored {
        case "snooze", "reminder", "remindMe": self = .remind
        default: self.init(rawValue: stored)
        }
    }

    var title: String {
        switch self {
        case .done: "Done"
        case .remind: "Remind me"
        case .trash: "Trash"
        case .star: "Star"
        case .read: "Read"
        case .move: "Move"
        }
    }

    var symbol: String {
        switch self {
        case .done: "checkmark"
        case .remind: "bell"
        case .trash: "trash"
        case .star: "star"
        case .read: "envelope.open"
        case .move: "folder"
        }
    }

    var action: ActionID {
        switch self {
        case .done: .markDone
        case .remind: .remind
        case .trash: .trash
        case .star: .toggleStar
        case .read: .toggleRead
        case .move: .move
        }
    }

    /// Whether the row leaves the list, so the swipe carries it off screen instead of springing back.
    var removesRow: Bool { self == .done || self == .trash }
}

@MainActor @Observable
final class SwipePreferences {
    static let shared = SwipePreferences()

    /// Swiping right reveals this at the leading edge.
    private(set) var leading: SwipeChoice

    /// Swiping left reveals this at the trailing edge.
    private(set) var trailing: SwipeChoice

    @ObservationIgnored private let defaults: UserDefaults
    static let leadingKey = "inbox.swipe.leading"
    static let trailingKey = "inbox.swipe.trailing"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        leading = defaults.string(forKey: Self.leadingKey).flatMap(SwipeChoice.init(stored:)) ?? .remind
        trailing = defaults.string(forKey: Self.trailingKey).flatMap(SwipeChoice.init(stored:)) ?? .done
    }

    func setLeading(_ choice: SwipeChoice) {
        leading = choice
        defaults.set(choice.rawValue, forKey: Self.leadingKey)
    }

    func setTrailing(_ choice: SwipeChoice) {
        trailing = choice
        defaults.set(choice.rawValue, forKey: Self.trailingKey)
    }
}

/// Two pickers for the swipe actions, for the overflow menu and for a settings page.
struct SwipeActionPickers: View {
    private let preferences = SwipePreferences.shared

    var body: some View {
        Picker("Swipe right", selection: Binding(get: { preferences.leading }, set: { preferences.setLeading($0) })) {
            ForEach(SwipeChoice.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
        }
        Picker("Swipe left", selection: Binding(get: { preferences.trailing }, set: { preferences.setTrailing($0) })) {
            ForEach(SwipeChoice.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
        }
    }
}
