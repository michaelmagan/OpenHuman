import Foundation
import MailFakes
import MailFeatures
import MailModel
import OpenHumanCore
import Testing
@testable import OpenHumanMail

/// A calendar window over a fake calendar with a hold the test opens, so a held write goes out only when asked.
@MainActor
struct PhoneCalendarFixture {
    static let zone = TimeZone(identifier: "America/Los_Angeles")!
    static let owner = "robin@example.com"
    static let guest = EmailAddress(name: "Sam Rivera", email: "sam@example.org")
    static let now = Date(timeIntervalSince1970: 1_791_000_000)

    static let own: CalendarAbilities = [.respond, .editDetails, .remove]
    static let fullEdit: CalendarAbilities = [.respond, .editDetails, .remove, .editFull]
    static let invited: CalendarAbilities = [.respond, .remove, .removeInvite]

    let env: AppEnvironment
    let calendar: FakeCalendar
    let model: CalendarWindowModel
    let hold = Gate()

    static func date(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }

    /// Three weekly occurrences of one series: the 25th of October, then the 1st and the 8th of November.
    static func series(organizer: Bool, guests: [EmailAddress]? = nil) -> [CalendarEvent] {
        let guests = guests ?? (organizer ? [guest] : [guest, FakeCorpus.me])
        return [("first", date(10, 25, 9)), ("middle", date(11, 1, 9)), ("last", date(11, 8, 9))].map { id, start in
            CalendarEvent(id: id, title: "Supplier sync", start: start, end: start.addingTimeInterval(1_800),
                          timeZone: zone.identifier, attendees: guests, organizerIsMe: organizer,
                          myResponse: organizer ? nil : .needsAction, recurringEventID: "weekly",
                          originalStartTime: .timed(start, timeZone: zone.identifier))
        }
    }

    static func single(guests: [EmailAddress], organizer: Bool = true) -> CalendarEvent {
        CalendarEvent(id: "one", title: "Planning", start: date(11, 1, 9), end: date(11, 1, 10), attendees: guests,
                      organizerIsMe: organizer, myResponse: organizer ? nil : .needsAction)
    }

    init(events: [CalendarEvent], abilities: CalendarAbilities = own,
         removalScopes: [CalendarRecurrenceScope] = CalendarRecurrenceScope.removalOptions) {
        let corpus = FakeCorpus.rich(threadCount: 4, now: Self.now)
        calendar = FakeCalendar(events: events, info: CalendarProviderInfo(name: "Google Calendar", account: Self.owner),
                                abilities: abilities, removalScopes: removalScopes)
        let connections = FakeCalendarConnections(providers: [Self.owner: calendar], windowAccount: Self.owner)
        env = AppEnvironment.fake(corpus: corpus, options: .init(remoteAck: .immediate), featureFlags: FeatureFlags(),
                                  calendar: calendar, calendarConnections: connections)
        let clock = Self.date(11, 1, 8)
        env.calendarSidebar?.timeZone = Self.zone
        env.calendarSidebar?.now = { clock }
        model = env.calendarWindow!
        model.timeZone = Self.zone
        model.firstWeekday = 1
        model.now = { clock }
        model.confirmsMovesOverride = false
        let gate = hold
        model.setHoldWaitForTesting { _ in await gate.pass() }
    }

    /// Opens the window and the card of one event.
    func open(_ id: String) async throws {
        await model.open()
        let event = try #require(model.shownEvents.first { $0.id == id })
        model.openEvent(event)
    }

    /// Lets every held write go out and waits for it.
    func finishHeld() async {
        hold.release()
        await model.finishHeldWritesForTesting()
    }

    var scopedRemovals: [ScopedRemoval] {
        calendar.calls.compactMap { call in
            if case .scopedRemove(let id, let scope, _) = call { return ScopedRemoval(id: id, scope: scope) }
            return nil
        }
    }

    var updates: [(id: String, changes: CalendarEventChanges, sendUpdates: CalendarSendUpdates)] {
        calendar.calls.compactMap { call in
            if case .update(let id, let changes, let sendUpdates) = call { return (id, changes, sendUpdates) }
            return nil
        }
    }

    var moves: [(id: String, start: Date, end: Date, sendUpdates: CalendarSendUpdates)] {
        calendar.calls.compactMap { call in
            if case .move(let id, let start, let end, let sendUpdates) = call { return (id, start, end, sendUpdates) }
            return nil
        }
    }

    var patches: [(id: String, patch: CalendarEventPatch, scope: CalendarRecurrenceScope)] {
        calendar.calls.compactMap { call in
            if case .patch(let id, let patch, let scope, _) = call { return (id, patch, scope) }
            return nil
        }
    }

    /// Everything that changes the calendar.
    var writes: [FakeCalendar.Call] {
        calendar.calls.filter {
            switch $0 {
            case .move, .update, .remove, .scopedRemove, .delete, .patch, .respond, .create: true
            case .events, .freeBusy, .window, .changes: false
            }
        }
    }
}

struct ScopedRemoval: Equatable {
    let id: String
    let scope: CalendarRecurrenceScope
}
