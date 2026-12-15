import Foundation
import MailFeatures
import MailModel
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EventEditorModelTests {
    static let zone = TimeZone(identifier: "America/Los_Angeles")!
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    func form(guests: [CalendarGuest] = [], location: String = "", notes: String = "", recurrence: [String] = [],
              wantsMeet: Bool = false, reminders: CalendarReminders = .calendarDefault) -> CalendarEventForm {
        CalendarEventForm(start: Self.start, end: Self.start.addingTimeInterval(3_600), timeZone: Self.zone.identifier,
                          guests: guests, location: location, notes: notes, wantsMeet: wantsMeet, recurrence: recurrence,
                          reminders: reminders)
    }

    // MARK: Reminders

    @Test func reminderMenuListsPresetsAndTogglesUpToTheLimit() {
        let none = EventReminderOptions.items(.calendarDefault)
        #expect(none.map(\.reminder.minutesBefore) == CalendarReminder.presets.sorted())
        #expect(none.allSatisfy { !$0.isOn && $0.isEnabled })

        var reminders = CalendarReminders.calendarDefault
        for minutes in [0, 5, 10, 30, 60] {
            reminders = EventReminderOptions.toggling(CalendarReminder(minutesBefore: minutes), in: reminders)
        }
        #expect(EventReminderOptions.current(reminders).count == CalendarReminder.maxCount)
        let full = EventReminderOptions.items(reminders)
        #expect(full.first { $0.reminder.minutesBefore == 1_440 }?.isEnabled == false, "a sixth can't be added")
        #expect(full.first { $0.reminder.minutesBefore == 5 }?.isEnabled == true, "an added one can still be removed")

        let fewer = EventReminderOptions.toggling(CalendarReminder(minutesBefore: 5), in: reminders)
        #expect(EventReminderOptions.current(fewer).count == 4)
        let ignored = EventReminderOptions.toggling(CalendarReminder(minutesBefore: 1_440), in: reminders)
        #expect(EventReminderOptions.current(ignored).count == CalendarReminder.maxCount)
    }

    @Test func reminderTitleNamesTheEarliestAndCountsTheRest() {
        #expect(EventReminderOptions.title(.calendarDefault) == "Calendar default")
        #expect(EventReminderOptions.title(.custom([])) == "None")
        let one = CalendarReminders.custom([CalendarReminder(minutesBefore: 10)])
        #expect(EventReminderOptions.title(one) == CalendarReminder(minutesBefore: 10).text)
        let two = CalendarReminders.custom([CalendarReminder(minutesBefore: 30), CalendarReminder(minutesBefore: 10)])
        #expect(EventReminderOptions.title(two).hasSuffix("+1"))
    }

    @Test func customReminderOutsidePresetsStaysInTheMenu() {
        let odd = CalendarReminder(minutesBefore: 45)
        let items = EventReminderOptions.items(.custom([odd]))
        #expect(items.contains { $0.reminder == odd && $0.isOn })
        #expect(items.map(\.reminder.minutesBefore) == items.map(\.reminder.minutesBefore).sorted())
    }

    // MARK: Colours and repeat

    @Test func colourChoicesStartWithTheCalendarColourAndKeepAnUnknownOne() {
        let plain = EventColourChoices.choices(including: nil)
        #expect(plain.count == 12)
        #expect(plain.first! == nil)
        #expect(EventColourChoices.choices(including: "5").count == 12)
        #expect(EventColourChoices.choices(including: "99").last! == "99")
        #expect(EventColourChoices.title(nil) == "Calendar colour")
    }

    @Test func repeatChoicesOfferCustomOnlyForARuleKeptAsItIs() {
        #expect(!EventRepeatChoices.presets(for: []).contains(.custom))
        #expect(!EventRepeatChoices.presets(for: CalendarRepeat.rules(.weekly)).contains(.custom))
        let odd = ["RRULE:FREQ=MONTHLY;BYDAY=2TU"]
        #expect(EventRepeatChoices.presets(for: odd).contains(.custom))
        #expect(EventRepeatChoices.selecting(.custom, from: odd) == odd)
        #expect(EventRepeatChoices.selecting(.daily, from: odd) == CalendarRepeat.rules(.daily))
        #expect(EventRepeatChoices.selecting(.none, from: odd).isEmpty)
    }

    // MARK: Rows that show

    @Test func fieldsShowByRightsOrByContent() {
        let rights = CalendarFieldRights.all
        #expect(EventEditorFields.shows(.title, rights: rights, form: form(), meetLink: nil))
        #expect(EventEditorFields.shows(.notes, rights: rights, form: form(), meetLink: nil))
    }

    // MARK: Guests

    @Test func typedGuestsJoinTheFormAndClearTheField() throws {
        let result = try #require(GuestEntry.commit("ann@example.com, bob@example.com", into: form()))
        #expect(result.clears)
        #expect(result.form.guests.map(\.email) == ["ann@example.com", "bob@example.com"])
    }

    @Test func nothingTypedChangesNothingAndTextThatIsNotAnAddressIsRefused() throws {
        let base = form()
        let nothing = try #require(GuestEntry.commit("   ", into: base))
        #expect(nothing.form == base)
        #expect(!nothing.clears)
        #expect(GuestEntry.commit("ann@example.com and some words", into: base) == nil)
    }

    // MARK: Time zones

    @Test func zoneSearchFindsACityAndListsEverythingForNoText() {
        let all = TimeZonePicker.matches("")
        #expect(all.count == TimeZone.knownTimeZoneIdentifiers.count)
        #expect(TimeZonePicker.matches("Paris").contains("Europe/Paris"))
        #expect(TimeZonePicker.matches("zzzzqq").isEmpty)
    }

    // MARK: Format

    @Test func durationReadsInHoursAndMinutes() {
        var f = form()
        f.end = f.start.addingTimeInterval(75 * 60)
        #expect(EventEditorFormat.duration(of: f) != nil)
        f.end = f.start
        #expect(EventEditorFormat.duration(of: f) == nil)
    }

    @Test func guestSecondLineShowsTheAddressWhenANameIsShown() {
        let named = CalendarGuest(email: "ann@example.com", name: "Ann", response: .accepted)
        #expect(EventEditorFormat.secondLine(named) == "ann@example.com · Accepted")
        let bare = CalendarGuest(email: "bob@example.com")
        #expect(EventEditorFormat.secondLine(bare) == nil)
    }
}
