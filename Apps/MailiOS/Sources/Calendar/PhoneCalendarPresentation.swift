import Foundation
import MailFeatures
import MailModel

/// The views the phone offers. The window model has no agenda, so the agenda reads the month period.
enum PhoneCalendarLayout: String, CaseIterable, Identifiable, Sendable {
    case agenda, day, threeDays, week, month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .agenda: String(localized: "Agenda")
        case .day: String(localized: "Day")
        case .threeDays: String(localized: "3 days")
        case .week: String(localized: "Week")
        case .month: String(localized: "Month")
        }
    }

    var systemImage: String {
        switch self {
        case .agenda: "list.bullet"
        case .day: "rectangle.split.1x2"
        case .threeDays: "rectangle.split.3x1"
        case .week: "calendar.day.timeline.leading"
        case .month: "calendar"
        }
    }

    var modelKind: CalendarViewKind {
        switch self {
        case .agenda, .month: .month
        case .day: .day
        case .threeDays: .threeDays
        case .week: .week
        }
    }

    var showsTimeGrid: Bool { self == .day || self == .threeDays || self == .week }

    /// What the picker offers in portrait. Week is the landscape view.
    static let portraitChoices: [PhoneCalendarLayout] = [.agenda, .day, .threeDays, .month]

    /// A phone held sideways shows seven days; month keeps its grid. Portrait never shows seven columns.
    static func effective(_ selected: PhoneCalendarLayout, isLandscape: Bool) -> PhoneCalendarLayout {
        if isLandscape { return selected == .month ? .month : .week }
        return selected == .week ? .threeDays : selected
    }
}

/// Remembers the layout the person picked, on this phone.
struct PhoneCalendarLayoutStore {
    static let key = "calendar.phoneLayout"
    var defaults: UserDefaults = .standard

    var layout: PhoneCalendarLayout {
        get { defaults.string(forKey: Self.key).flatMap(PhoneCalendarLayout.init(rawValue:)) ?? .agenda }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.key) }
    }
}

/// Turns the window model's events, period and clock into what the phone draws: agenda sections, the time grid and
/// month cells. Pure: the calendar (time zone and first weekday), `now` and the locale are inputs, never read from
/// the machine.
struct PhoneCalendarPresentation {
    struct Row: Identifiable, Hashable {
        let id: String
        let event: CalendarEvent
        let day: Date
        let colorIndex: Int
        let timeText: String
        let isAllDay: Bool
        let isDeclined: Bool
        let isInvited: Bool
        let isTentative: Bool
        let isPast: Bool
        let isNow: Bool
        let startsBefore: Bool
        let endsAfter: Bool

        var location: String? {
            let text = event.location?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }

        var displayTitle: String { event.title.isEmpty ? String(localized: "(No title)") : event.title }

        var accessibilityLabel: String {
            var parts = [displayTitle, isAllDay ? String(localized: "All day") : timeText]
            if let location { parts.append(location) }
            if isDeclined { parts.append(String(localized: "Declined")) }
            if isInvited { parts.append(String(localized: "Not answered")) }
            if isTentative { parts.append(String(localized: "Maybe")) }
            return parts.joined(separator: ", ")
        }
    }

    struct Section: Identifiable, Hashable {
        let day: Date
        let isToday: Bool
        let rows: [Row]
        var id: Date { day }
    }

    struct MonthDay: Identifiable, Hashable {
        let cell: CalendarMonthGrid.Cell
        /// Colour indexes of the day's events, one per source colour, at most `maxDots`
        let dots: [Int]
        var day: Date { cell.day }
        var id: Date { cell.day }
        var hasEvents: Bool { !cell.events.isEmpty }
    }

    static let maxDots = 3

    let events: [CalendarEvent]
    let period: CalendarPeriod
    let calendar: Calendar
    let now: Date
    let locale: Locale
    let colorIndex: (CalendarEvent) -> Int

    init(events: [CalendarEvent], period: CalendarPeriod, calendar: Calendar, now: Date,
         locale: Locale = .current, colorIndex: @escaping (CalendarEvent) -> Int = CalendarDayTimeline.colorIndex(for:)) {
        self.events = events
        self.period = period
        self.calendar = calendar
        self.now = now
        self.locale = locale
        self.colorIndex = colorIndex
    }

    var timeZone: TimeZone { calendar.timeZone }

    // MARK: Days

    func nextMidnight(after day: Date) -> Date {
        let next = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
        return calendar.startOfDay(for: next)
    }

    func isToday(_ day: Date) -> Bool { calendar.isDate(day, inSameDayAs: now) }

    /// The days the agenda lists: the month's own days, or every day of a shorter period.
    var agendaDays: [Date] {
        guard let month = period.month else { return period.days }
        return period.days.filter { calendar.isDate($0, equalTo: month, toGranularity: .month) }
    }

    // MARK: Agenda

    /// Days with events, plus today when it falls in the period, so the now marker always has a place.
    func sections() -> [Section] {
        agendaDays.compactMap { day in
            let rows = rows(on: day)
            let today = isToday(day)
            guard !rows.isEmpty || today else { return nil }
            return Section(day: day, isToday: today, rows: rows)
        }
    }

    /// Where the now marker sits in today's section: before the first timed event that has not ended, or at the end.
    func nowMarkerIndex(in section: Section) -> Int? {
        guard section.isToday else { return nil }
        return section.rows.firstIndex { !$0.isAllDay && !$0.isPast } ?? section.rows.count
    }

    /// Events touching `day`, all-day first, then by start. A multi-day event appears on each day it covers.
    func rows(on day: Date) -> [Row] {
        let start = calendar.startOfDay(for: day)
        let end = nextMidnight(after: start)
        let todays = events.filter { $0.overlaps(from: start, to: end) }.sorted { a, b in
            let aAll = CalendarTimeGrid.belongsInAllDayRow(a), bAll = CalendarTimeGrid.belongsInAllDayRow(b)
            if aAll != bAll { return aAll }
            if a.start != b.start { return a.start < b.start }
            return a.copyKey < b.copyKey
        }
        return todays.map { row($0, day: start, next: end) }
    }

    private func row(_ event: CalendarEvent, day: Date, next: Date) -> Row {
        let allDay = CalendarTimeGrid.belongsInAllDayRow(event)
        let attendance = event.drawnAttendance
        let startsBefore = event.start < day
        let endsAfter = event.end > next
        return Row(id: "\(event.copyKey)@\(event.start.timeIntervalSince1970)#\(day.timeIntervalSince1970)", event: event,
                   day: day, colorIndex: colorIndex(event), timeText: timeText(event, startsBefore: startsBefore,
                                                                             endsAfter: endsAfter, allDay: allDay),
                   isAllDay: allDay, isDeclined: attendance == .declined, isInvited: attendance == .invited,
                   isTentative: attendance == .maybe, isPast: event.end <= now,
                   isNow: !allDay && event.start <= now && now < event.end, startsBefore: startsBefore,
                   endsAfter: endsAfter)
    }

    private var timeStyle: Date.FormatStyle {
        Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: timeZone)
    }

    private func timeText(_ event: CalendarEvent, startsBefore: Bool, endsAfter: Bool, allDay: Bool) -> String {
        if allDay || (startsBefore && endsAfter) { return String(localized: "All day") }
        if startsBefore { return String(localized: "Until \(event.end.formatted(timeStyle))") }
        if endsAfter { return event.start.formatted(timeStyle) }
        let range = Date.IntervalFormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar,
                                             timeZone: timeZone)
        return (event.start..<max(event.start, event.end)).formatted(range)
    }

    // MARK: Time grid

    func timeGrid() -> CalendarTimeGrid {
        CalendarTimeGrid(days: period.days, events: events, timeZone: timeZone, now: now, colorIndex: colorIndex)
    }

    // MARK: Month

    func monthWeeks() -> [[MonthDay]] {
        CalendarMonthGrid(period: period, events: events, timeZone: timeZone, now: now).weeks.map { week in
            week.map { cell in
                var seen: [Int] = []
                for event in cell.events {
                    let index = colorIndex(event)
                    if !seen.contains(index) { seen.append(index) }
                }
                return MonthDay(cell: cell, dots: Array(seen.prefix(Self.maxDots)))
            }
        }
    }

    /// Weekday initials in the order the weeks start, for the month header.
    var weekdaySymbols: [String] {
        var localized = calendar
        localized.locale = locale
        let symbols = localized.veryShortStandaloneWeekdaySymbols
        guard symbols.count == 7 else { return symbols }
        let first = max(1, min(calendar.firstWeekday, 7)) - 1
        return Array(symbols[first...] + symbols[..<first])
    }

    // MARK: Titles

    func title(for layout: PhoneCalendarLayout) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
        switch layout {
        case .agenda, .month:
            return period.titleDay.formatted(style.month(.wide).year())
        case .day:
            return (period.days.first ?? period.start).formatted(style.weekday(.wide).month(.wide).day())
        case .threeDays, .week:
            guard let first = period.days.first, let last = period.days.last else { return "" }
            let short = style.month(.abbreviated).day()
            return "\(first.formatted(short)) – \(last.formatted(short))"
        }
    }

    func weekdayLabel(_ day: Date) -> String {
        day.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).weekday(.abbreviated))
    }

    func dayNumber(_ day: Date) -> String {
        day.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).day())
    }

    func sectionTitle(_ day: Date) -> String {
        day.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
            .weekday(.wide).month(.wide).day())
    }

    func hourLabel(_ hour: Int) -> String {
        let day = calendar.startOfDay(for: period.start)
        let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day
        return date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour())
    }

    // MARK: New events

    /// Where "+" starts a new event: the next half hour when the period shows now, else 9:00 on the focus day.
    static func newEventStart(now: Date, focusDay: Date, period: CalendarPeriod, calendar: Calendar) -> Date {
        if period.contains(now) {
            let minute = calendar.component(.minute, from: now)
            let hourStart = calendar.date(bySettingHour: calendar.component(.hour, from: now), minute: 0, second: 0,
                                          of: now) ?? now
            return hourStart.addingTimeInterval(minute < 30 ? 30 * 60 : 60 * 60)
        }
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: focusDay) ?? focusDay
    }
}
