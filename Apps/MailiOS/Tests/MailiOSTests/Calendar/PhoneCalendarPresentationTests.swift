import Foundation
import MailFeatures
import MailModel
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PhoneCalendarPresentationTests {
    static let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
    static let auckland = TimeZone(identifier: "Pacific/Auckland")!
    static let english = Locale(identifier: "en_US")

    static func makeCalendar(_ zone: TimeZone = losAngeles, firstWeekday: Int = 1) -> Calendar {
        var calendar = CalendarDateMentions.calendar(zone)
        calendar.firstWeekday = firstWeekday
        return calendar
    }

    static func date(_ calendar: Calendar, _ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    static func event(_ id: String, _ title: String = "Event", from start: Date, to end: Date, allDay: Bool = false,
                      account: String? = nil, response: CalendarResponse? = nil) -> CalendarEvent {
        CalendarEvent(id: id, title: title, start: start, end: end, isAllDay: allDay, account: account, myResponse: response)
    }

    static func presentation(_ events: [CalendarEvent], kind: CalendarViewKind = .month, around day: Date? = nil,
                             now: Date? = nil, calendar: Calendar = makeCalendar(),
                             colorIndex: @escaping (CalendarEvent) -> Int = { _ in 0 }) -> PhoneCalendarPresentation {
        let anchor = day ?? date(calendar, 2026, 12, 15)
        let period = CalendarPeriod.containing(anchor, kind: kind, calendar: calendar)
        return PhoneCalendarPresentation(events: events, period: period, calendar: calendar,
                                         now: now ?? date(calendar, 2026, 12, 15, 12), locale: english,
                                         colorIndex: colorIndex)
    }

    // MARK: Agenda

    @Test func agendaGroupsEventsByDayAllDayFirst() {
        let c = Self.makeCalendar()
        let events = [
            Self.event("late", from: Self.date(c, 2026, 12, 15, 15), to: Self.date(c, 2026, 12, 15, 16)),
            Self.event("early", from: Self.date(c, 2026, 12, 15, 9), to: Self.date(c, 2026, 12, 15, 10)),
            Self.event("holiday", from: Self.date(c, 2026, 12, 15), to: Self.date(c, 2026, 12, 16), allDay: true),
            Self.event("next", from: Self.date(c, 2026, 12, 17, 9), to: Self.date(c, 2026, 12, 17, 10)),
        ]
        let sections = Self.presentation(events).sections()
        #expect(sections.map(\.day) == [Self.date(c, 2026, 12, 15), Self.date(c, 2026, 12, 17)])
        #expect(sections[0].rows.map(\.event.id) == ["holiday", "early", "late"])
        #expect(sections[0].rows.first?.isAllDay == true)
        #expect(sections[0].isToday)
        #expect(sections[1].isToday == false)
    }

    @Test func agendaAlwaysListsTodayEvenWithoutEvents() {
        let sections = Self.presentation([]).sections()
        #expect(sections.count == 1)
        #expect(sections[0].isToday)
        #expect(sections[0].rows.isEmpty)
    }

    @Test func agendaListsOnlyTheMonthsOwnDays() {
        let c = Self.makeCalendar()
        // Nov 30 shows in the December grid but is not a December day
        let events = [Self.event("nov", from: Self.date(c, 2026, 11, 30, 9), to: Self.date(c, 2026, 11, 30, 10))]
        let sections = Self.presentation(events).sections()
        #expect(sections.map(\.rows.count) == [0])
    }

    @Test func overnightEventAppearsOnEachDayItCovers() {
        let c = Self.makeCalendar()
        let overnight = Self.event("night", from: Self.date(c, 2026, 12, 14, 22), to: Self.date(c, 2026, 12, 15, 6))
        let presentation = Self.presentation([overnight])
        let first = presentation.rows(on: Self.date(c, 2026, 12, 14))
        let second = presentation.rows(on: Self.date(c, 2026, 12, 15))
        #expect(first.count == 1 && second.count == 1)
        #expect(first[0].endsAfter && !first[0].startsBefore)
        #expect(second[0].startsBefore && !second[0].endsAfter)
        #expect(presentation.rows(on: Self.date(c, 2026, 12, 16)).isEmpty)
    }

    @Test func declinedInvitedAndPastEventsAreFlagged() {
        let c = Self.makeCalendar()
        let events = [
            Self.event("declined", from: Self.date(c, 2026, 12, 15, 9), to: Self.date(c, 2026, 12, 15, 10), response: .declined),
            Self.event("open", from: Self.date(c, 2026, 12, 15, 11), to: Self.date(c, 2026, 12, 15, 13)),
            Self.event("ahead", from: Self.date(c, 2026, 12, 15, 14), to: Self.date(c, 2026, 12, 15, 15)),
        ]
        let rows = Self.presentation(events).rows(on: Self.date(c, 2026, 12, 15))
        #expect(rows.map(\.isDeclined) == [true, false, false])
        #expect(rows.map(\.isPast) == [true, false, false])
        #expect(rows.map(\.isNow) == [false, true, false])
    }

    @Test func nowMarkerSitsBeforeTheFirstEventThatHasNotEnded() {
        let c = Self.makeCalendar()
        let events = [
            Self.event("done", from: Self.date(c, 2026, 12, 15, 8), to: Self.date(c, 2026, 12, 15, 9)),
            Self.event("ahead", from: Self.date(c, 2026, 12, 15, 14), to: Self.date(c, 2026, 12, 15, 15)),
        ]
        let presentation = Self.presentation(events)
        let today = presentation.sections().first { $0.isToday }!
        #expect(presentation.nowMarkerIndex(in: today) == 1)
        let later = Self.presentation(events, now: Self.date(c, 2026, 12, 15, 18))
        #expect(later.nowMarkerIndex(in: later.sections().first { $0.isToday }!) == 2)
        let other = Self.presentation(events, now: Self.date(c, 2026, 12, 16, 8))
        #expect(other.sections().allSatisfy { other.nowMarkerIndex(in: $0) == nil || $0.isToday })
    }

    // MARK: Time zones and daylight saving

    @Test func daylightSavingDaysAreTwentyThreeAndTwentyFiveHours() {
        let la = Self.makeCalendar()
        let presentation = Self.presentation([], calendar: la)
        let spring = Self.date(la, 2027, 3, 14)
        let fall = Self.date(la, 2026, 11, 1)
        #expect(presentation.nextMidnight(after: spring).timeIntervalSince(spring) == 23 * 3_600)
        #expect(presentation.nextMidnight(after: fall).timeIntervalSince(fall) == 25 * 3_600)
        let nz = Self.makeCalendar(Self.auckland)
        let nzPresentation = Self.presentation([], calendar: nz)
        let nzSpring = Self.date(nz, 2026, 9, 27)
        let nzFall = Self.date(nz, 2027, 4, 4)
        #expect(nzPresentation.nextMidnight(after: nzSpring).timeIntervalSince(nzSpring) == 23 * 3_600)
        #expect(nzPresentation.nextMidnight(after: nzFall).timeIntervalSince(nzFall) == 25 * 3_600)
    }

    @Test func aDayIsDecidedInTheCalendarsTimeZone() {
        // 02:30 on Dec 15 in Auckland is still the 14th in Los Angeles
        let nz = Self.makeCalendar(Self.auckland)
        let late = Self.event("late", from: Self.date(nz, 2026, 12, 15, 2, 30), to: Self.date(nz, 2026, 12, 15, 2, 45))
        let auckland = Self.presentation([late], around: Self.date(nz, 2026, 12, 15), now: Self.date(nz, 2026, 12, 15, 9),
                                         calendar: nz)
        #expect(auckland.rows(on: Self.date(nz, 2026, 12, 15)).count == 1)
        #expect(auckland.rows(on: Self.date(nz, 2026, 12, 14)).isEmpty)
        let la = Self.makeCalendar()
        let sameInstantInLA = Self.presentation([late], around: Self.date(la, 2026, 12, 14), calendar: la)
        #expect(sameInstantInLA.rows(on: Self.date(la, 2026, 12, 14)).count == 1)
        #expect(sameInstantInLA.rows(on: Self.date(la, 2026, 12, 15)).isEmpty)
    }

    // MARK: Time grid

    @Test func nowLineSitsAtTheFractionOfTheDay() {
        let c = Self.makeCalendar()
        let presentation = Self.presentation([], kind: .day, now: Self.date(c, 2026, 12, 15, 12))
        let grid = presentation.timeGrid()
        #expect(grid.now?.dayIndex == 0)
        #expect(grid.now?.offset == 0.5)
        let other = Self.presentation([], kind: .day, around: Self.date(c, 2026, 12, 20), now: Self.date(c, 2026, 12, 15, 12))
        #expect(other.timeGrid().now == nil)
    }

    @Test func overlappingEventsShareColumnsLikeTheMacGrid() {
        let c = Self.makeCalendar()
        let events = [
            Self.event("a", from: Self.date(c, 2026, 12, 15, 9), to: Self.date(c, 2026, 12, 15, 11)),
            Self.event("b", from: Self.date(c, 2026, 12, 15, 10), to: Self.date(c, 2026, 12, 15, 12)),
            Self.event("c", from: Self.date(c, 2026, 12, 15, 13), to: Self.date(c, 2026, 12, 15, 14)),
        ]
        let blocks = Self.presentation(events, kind: .day).timeGrid().blocks
        let byID = Dictionary(uniqueKeysWithValues: blocks.map { ($0.event.id, $0) })
        #expect(byID["a"]?.columns == 2 && byID["b"]?.columns == 2)
        #expect(byID["a"]?.column != byID["b"]?.column)
        #expect(byID["c"]?.columns == 1)
    }

    @Test func threeDayAndWeekPeriodsCoverTheirDays() {
        let sunday = Self.makeCalendar(firstWeekday: 1)
        let monday = Self.makeCalendar(firstWeekday: 2)
        #expect(Self.presentation([], kind: .threeDays, calendar: sunday).period.days.count == 3)
        let week = Self.presentation([], kind: .week, calendar: sunday).period.days
        #expect(week.count == 7)
        #expect(week.first == Self.date(sunday, 2026, 12, 13))
        #expect(Self.presentation([], kind: .week, calendar: monday).period.days.first == Self.date(monday, 2026, 12, 14))
    }

    // MARK: Month

    @Test func monthGridHasFourFiveOrSixRows() {
        let c = Self.makeCalendar()
        let february = Self.presentation([], around: Self.date(c, 2026, 2, 10), calendar: c)
        #expect(february.monthWeeks().count == 4)
        #expect(Self.presentation([], calendar: c).monthWeeks().count == 5)
        let may = Self.presentation([], around: Self.date(c, 2027, 5, 10), calendar: c)
        #expect(may.monthWeeks().count == 6)
        let monday = Self.makeCalendar(firstWeekday: 2)
        #expect(Self.presentation([], around: Self.date(monday, 2027, 5, 10), calendar: monday).monthWeeks().count == 6)
    }

    @Test func monthWeeksStartOnTheFirstWeekday() {
        let sunday = Self.makeCalendar(firstWeekday: 1)
        let monday = Self.makeCalendar(firstWeekday: 2)
        #expect(Self.presentation([], calendar: sunday).monthWeeks().first?.first?.day == Self.date(sunday, 2026, 11, 29))
        #expect(Self.presentation([], calendar: monday).monthWeeks().first?.first?.day == Self.date(monday, 2026, 11, 30))
        #expect(Self.presentation([], calendar: sunday).weekdaySymbols == ["S", "M", "T", "W", "T", "F", "S"])
        #expect(Self.presentation([], calendar: monday).weekdaySymbols == ["M", "T", "W", "T", "F", "S", "S"])
    }

    @Test func monthDaysCarryOneDotPerSourceColour() {
        let c = Self.makeCalendar()
        let day = Self.date(c, 2026, 12, 15)
        let events = [
            Self.event("1", from: day.addingTimeInterval(9 * 3_600), to: day.addingTimeInterval(10 * 3_600), account: "a@x.test"),
            Self.event("2", from: day.addingTimeInterval(11 * 3_600), to: day.addingTimeInterval(12 * 3_600), account: "a@x.test"),
            Self.event("3", from: day.addingTimeInterval(13 * 3_600), to: day.addingTimeInterval(14 * 3_600), account: "b@x.test"),
        ]
        let presentation = Self.presentation(events, colorIndex: { $0.account == "a@x.test" ? 0 : 3 })
        let cell = presentation.monthWeeks().flatMap { $0 }.first { $0.day == day }
        #expect(cell?.dots == [0, 3])
        #expect(cell?.cell.isToday == true)
        let empty = presentation.monthWeeks().flatMap { $0 }.first { $0.day == Self.date(c, 2026, 12, 16) }
        #expect(empty?.dots.isEmpty == true)
        #expect(empty?.hasEvents == false)
    }

    @Test func monthDaysOutsideTheMonthAreMarked() {
        let weeks = Self.presentation([]).monthWeeks()
        #expect(weeks.first?.first?.cell.isInMonth == false)
        #expect(weeks.flatMap { $0 }.filter(\.cell.isInMonth).count == 31)
    }

    // MARK: Titles and layouts

    @Test func titlesNameThePeriod() {
        let presentation = Self.presentation([])
        #expect(presentation.title(for: .month).contains("December"))
        #expect(presentation.title(for: .agenda).contains("2026"))
        #expect(Self.presentation([], kind: .day).title(for: .day).contains("15"))
        #expect(Self.presentation([], kind: .threeDays).title(for: .threeDays).contains("–"))
    }

    @Test func newEventStartsAtTheNextHalfHourOrNineOnAnotherDay() {
        let c = Self.makeCalendar()
        let period = CalendarPeriod.containing(Self.date(c, 2026, 12, 15), kind: .day, calendar: c)
        let focus = Self.date(c, 2026, 12, 15)
        #expect(PhoneCalendarPresentation.newEventStart(now: Self.date(c, 2026, 12, 15, 10, 10), focusDay: focus,
                                                        period: period, calendar: c) == Self.date(c, 2026, 12, 15, 10, 30))
        #expect(PhoneCalendarPresentation.newEventStart(now: Self.date(c, 2026, 12, 15, 10, 40), focusDay: focus,
                                                        period: period, calendar: c) == Self.date(c, 2026, 12, 15, 11))
        let later = Self.date(c, 2026, 12, 20)
        #expect(PhoneCalendarPresentation.newEventStart(now: Self.date(c, 2026, 12, 14, 10), focusDay: later,
                                                        period: period, calendar: c) == Self.date(c, 2026, 12, 20, 9))
    }

    @Test func landscapeShowsSevenDaysAndMonthKeepsItsGrid() {
        for layout in [PhoneCalendarLayout.agenda, .day, .threeDays, .week] {
            #expect(PhoneCalendarLayout.effective(layout, isLandscape: true) == .week)
        }
        #expect(PhoneCalendarLayout.effective(.month, isLandscape: true) == .month)
        #expect(PhoneCalendarLayout.effective(.agenda, isLandscape: false) == .agenda)
        #expect(PhoneCalendarLayout.effective(.week, isLandscape: false) == .threeDays)
        #expect(PhoneCalendarLayout.week.modelKind.dayCount == 7)
        #expect(!PhoneCalendarLayout.portraitChoices.contains(.week))
    }

    @Test func theLayoutChoiceIsRemembered() throws {
        let suite = "PhoneCalendarLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PhoneCalendarLayoutStore(defaults: defaults)
        #expect(store.layout == .agenda)
        store.layout = .month
        #expect(PhoneCalendarLayoutStore(defaults: defaults).layout == .month)
    }

    @Test func swipesPageOnlyWhenMostlyHorizontal() {
        #expect(CalendarScreen.pageStep(for: CGSize(width: -120, height: 10)) == 1)
        #expect(CalendarScreen.pageStep(for: CGSize(width: 120, height: -10)) == -1)
        #expect(CalendarScreen.pageStep(for: CGSize(width: 40, height: 0)) == nil)
        #expect(CalendarScreen.pageStep(for: CGSize(width: 100, height: 90)) == nil)
    }
}
