import Foundation
import MailFeatures
import MailModel
import MailTheme

/// Which editor rows show for a form and what their text says. Pure over the form and its rights, so every case
/// is testable without a view.
enum EventEditorFields {
    /// A field the event's calendar can't keep is left out, unless the event already has something in it.
    static func shows(_ field: CalendarFormField, rights: CalendarFieldRights, form: CalendarEventForm,
                      meetLink: URL?) -> Bool {
        if rights.shows(field) { return true }
        switch field {
        case .title, .time: return true
        case .guests: return !form.guests.isEmpty
        case .meet: return meetLink != nil || form.wantsMeet
        case .location: return !form.location.isEmpty
        case .notes: return !form.notes.isEmpty
        case .repeats: return !form.recurrence.isEmpty
        case .timeZone, .guestPermissions, .calendar, .reminders, .busy, .visibility, .color: return false
        }
    }

    /// The reason a locked field gives, unless it repeats the one the whole form already states.
    static func lockNote(_ field: CalendarFormField, rights: CalendarFieldRights) -> String? {
        guard let reason = rights.access(field).reason, reason != rights.summary else { return nil }
        return reason
    }
}

enum EventEditorFormat {
    static func permissions(_ permissions: CalendarGuestPermissions) -> String {
        var parts: [String] = []
        if permissions.canModify { parts.append(String(localized: "Modify")) }
        if permissions.canInviteOthers { parts.append(String(localized: "Invite others")) }
        if permissions.canSeeGuestList { parts.append(String(localized: "See guests")) }
        return parts.isEmpty ? String(localized: "None") : parts.joined(separator: ", ")
    }

    static func answer(_ response: CalendarResponse?) -> String? {
        switch response {
        case .accepted: String(localized: "Accepted")
        case .declined: String(localized: "Declined")
        case .tentative: String(localized: "Maybe")
        case .needsAction, nil: nil
        }
    }

    /// The line under a guest's name: the address when a name is shown, and their answer once given.
    static func secondLine(_ guest: CalendarGuest) -> String? {
        let parts = [guest.name == nil ? nil : guest.email, answer(guest.response)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func spoken(_ guest: CalendarGuest) -> String {
        [guest.name ?? guest.email, answer(guest.response), guest.isOptional ? String(localized: "optional") : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    static func zoneTitle(_ identifier: String) -> String { identifier.replacingOccurrences(of: "_", with: " ") }

    /// The event's length under Ends: "1h 15m", or the number of days for an all-day event.
    static func duration(of form: CalendarEventForm) -> String? {
        guard form.end > form.start else { return nil }
        if form.isAllDay {
            let calendar = form.calendar
            let days = max(calendar.dateComponents([.day], from: calendar.startOfDay(for: form.start),
                                                   to: calendar.startOfDay(for: form.end)).day ?? 1, 1)
            return Duration.seconds(days * 86_400).formatted(.units(allowed: [.days], width: .wide))
        }
        let minutes = Int((form.end.timeIntervalSince(form.start) / 60).rounded())
        guard minutes > 0 else { return nil }
        return Duration.seconds(minutes * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow))
    }

    static func sendUpdatesTitle(_ choice: CalendarSendUpdates) -> String { CalendarSendUpdatesPolicy.title(choice) }
}

/// The reminders menu: Calendar default, None, then a checkmark per reminder, at most five.
enum EventReminderOptions {
    struct Item: Hashable, Identifiable {
        let reminder: CalendarReminder
        let title: String
        let isOn: Bool
        let isEnabled: Bool
        var id: String { reminder.id }
    }

    static func current(_ reminders: CalendarReminders) -> [CalendarReminder] {
        switch reminders {
        case .calendarDefault: []
        case .custom(let list): list
        }
    }

    static func ordered(_ a: CalendarReminder, _ b: CalendarReminder) -> Bool {
        (a.minutesBefore, a.method.rawValue) < (b.minutesBefore, b.method.rawValue)
    }

    static func itemTitle(_ reminder: CalendarReminder) -> String {
        reminder.method == .email ? String(localized: "Email, \(reminder.text)") : reminder.text
    }

    static func title(_ reminders: CalendarReminders) -> String {
        switch reminders {
        case .calendarDefault:
            return String(localized: "Calendar default")
        case .custom(let list):
            guard let first = list.sorted(by: ordered).first else { return String(localized: "None") }
            let lead = itemTitle(first)
            return list.count == 1 ? lead : String(localized: "\(lead), +\(list.count - 1)")
        }
    }

    static func items(_ reminders: CalendarReminders) -> [Item] {
        let chosen = current(reminders)
        var all = CalendarReminder.presets.map { CalendarReminder(minutesBefore: $0) }
        for reminder in chosen where !all.contains(reminder) { all.append(reminder) }
        let full = chosen.count >= CalendarReminder.maxCount
        return all.sorted(by: ordered).map { reminder in
            let on = chosen.contains(reminder)
            return Item(reminder: reminder, title: itemTitle(reminder), isOn: on, isEnabled: on || !full)
        }
    }

    static func toggling(_ reminder: CalendarReminder, in reminders: CalendarReminders) -> CalendarReminders {
        var list = current(reminders)
        if let index = list.firstIndex(of: reminder) {
            list.remove(at: index)
        } else if list.count < CalendarReminder.maxCount {
            list.append(reminder)
        }
        return .custom(list)
    }
}

/// The event colours Google offers, by number; nil follows the calendar's colour.
enum EventColourChoices {
    static let numbers = Array(1...11)

    static func choices(including current: String?) -> [String?] {
        var all: [String?] = [nil] + numbers.map { Optional(String($0)) }
        if let current, !all.contains(current) { all.append(current) }
        return all
    }

    static func title(_ id: String?) -> String {
        guard let id else { return String(localized: "Calendar colour") }
        return String(localized: "Colour \(id)")
    }

    static func ink(_ id: String?, tokens: ThemeTokens) -> ThemeColor? {
        guard let number = id.flatMap({ Int($0) }) else { return nil }
        return CalendarPalette.ink(number, tokens: tokens)
    }
}

/// How the editor's repeat row reads and what it writes.
enum EventRepeatChoices {
    /// The presets on offer: "Custom" shows only for a rule Mail keeps as it is.
    static func presets(for recurrence: [String]) -> [CalendarRepeat.Preset] {
        let current = CalendarRepeat.preset(of: recurrence)
        return CalendarRepeat.Preset.allCases.filter { $0 != .custom || current == .custom }
    }

    static func selecting(_ preset: CalendarRepeat.Preset, from recurrence: [String]) -> [String] {
        preset == .custom ? recurrence : CalendarRepeat.rules(preset)
    }
}
