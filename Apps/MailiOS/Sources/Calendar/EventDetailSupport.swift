import Foundation
import MailFeatures
import MailModel

/// What the detail sheet offers for a card, apart from the view.
enum EventDetailActions {
    enum Removal: Equatable {
        case delete
        case removeInvite
        case decline(String)
        case none
    }

    /// Delete for the user's own event, Remove for an invitation they can take off their calendar, or Decline when
    /// someone else organizes it and the calendar can't remove it.
    static func removal(for card: CalendarEventCard) -> Removal {
        guard !card.event.id.isEmpty else { return .none }
        if card.form != nil {
            switch card.rights.delete {
            case .delete: return .delete
            case .removeInvite: return .removeInvite
            case .declineInstead(let why): return .decline(why)
            case .unavailable: return .none
            }
        }
        guard card.canRemove else { return .none }
        return card.removesInvite ? .removeInvite : .delete
    }

    static func canEdit(_ card: CalendarEventCard) -> Bool {
        card.form != nil && card.rights.hasAnyEditable
    }

    /// A card without a full form (a calendar that edits only title, place, notes and time) is edited in place, as
    /// on the Mac: its fields turn into inputs with Save and Cancel.
    static func editsInPlace(_ card: CalendarEventCard) -> Bool {
        CalendarCardMode.make(card, userAskedToEdit: false) == .legacyEdit
    }

    /// The times the in-place editor shows: the end never goes before the start.
    static func moved(_ card: CalendarEventCard, start: Date) -> CalendarEventCard {
        var card = card
        let length = max(card.end.timeIntervalSince(card.start), 15 * 60)
        card.start = start
        card.end = start.addingTimeInterval(length)
        return card
    }

    static func canDuplicate(_ card: CalendarEventCard) -> Bool {
        canEdit(card) && !card.event.id.isEmpty
    }

    /// The row's own answer buttons sit in the footer only for an event on one calendar; a meeting on several is
    /// answered on each copy's row.
    static func answersInFooter(_ card: CalendarEventCard) -> Bool {
        card.canRespond && card.copies.isEmpty
    }

    static func removalTitle(_ removal: Removal, card: CalendarEventCard) -> String? {
        switch removal {
        case .delete: String(localized: "Delete event")
        case .removeInvite:
            card.copies.count > 1 ? String(localized: "Remove from \(card.calendarKey)")
                                  : String(localized: "Remove from Calendar")
        case .decline: String(localized: "Decline")
        case .none: nil
        }
    }

    /// A place as a link: a web address opens as it is, anything else searches Maps.
    static func placeURL(_ place: String) -> URL? {
        let trimmed = place.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
           url.host() != nil {
            return url
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "maps.apple.com"
        components.path = "/"
        components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return components.url
    }

    /// A short form of a link for under the Join button.
    static func shortLink(_ url: URL) -> String {
        let text = url.absoluteString
        for scheme in ["https://", "http://"] where text.lowercased().hasPrefix(scheme) {
            return String(text.dropFirst(scheme.count))
        }
        return text
    }
}
