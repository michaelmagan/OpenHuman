import Foundation
import MailModel
import MailRender

// The free times offered in an email: which zones they are written in, the options they were found with, and the
// times the person adds or takes out on the day view
extension CalendarSidebarModel {
    // The zones chosen last; at first the person's own zone and the second zone from Settings
    public var availabilityZones: [TimeZone] {
        if let ids = availabilityZonesSetting.value {
            let chosen = CalendarAvailability.unique(ids.compactMap(TimeZone.init(identifier:)))
            if !chosen.isEmpty { return chosen }
        }
        return [timeZone] + (secondTimeZone.map { [$0] } ?? [])
    }

    public func addAvailabilityZone(_ identifier: String) async {
        guard TimeZone(identifier: identifier) != nil else { return }
        var ids = availabilityZones.map(\.identifier)
        guard !ids.contains(identifier) else { return }
        ids.append(identifier)
        await availabilityZonesSetting.set(ids)
    }

    // The last zone stays, so the times always say which zone they are in
    public func removeAvailabilityZone(_ identifier: String) async {
        var ids = availabilityZones.map(\.identifier)
        ids.removeAll { $0 == identifier }
        guard !ids.isEmpty else { return }
        await availabilityZonesSetting.set(ids)
    }

    nonisolated public static func zoneCity(_ identifier: String) -> String {
        let last = identifier.split(separator: "/").last.map(String.init) ?? identifier
        return last.replacingOccurrences(of: "_", with: " ")
    }

    // Zones whose city, region or identifier contains every typed word; cities that start with the text come first
    nonisolated public static func zoneMatches(_ query: String, among identifiers: [String] = TimeZone.knownTimeZoneIdentifiers,
                                   limit: Int = 8) -> [String] {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "/" }).map(String.init)
        guard !words.isEmpty else { return [] }
        let typed = words.joined(separator: " ")
        let matched = identifiers.compactMap { id -> (id: String, startsWithCity: Bool)? in
            let haystack = id.lowercased().replacingOccurrences(of: "_", with: " ")
            guard words.allSatisfy({ haystack.contains($0) }) else { return nil }
            return (id, zoneCity(id).lowercased().hasPrefix(typed))
        }
        return matched.sorted { a, b in
            a.startsWithCity != b.startsWithCity ? a.startsWithCity : a.id < b.id
        }.prefix(limit).map(\.id)
    }

    public func availabilityOptions() async -> CalendarAvailability.Options {
        CalendarAvailability.Options(minutes: await stored(availabilityMinutesSetting),
                                     days: await stored(availabilityDaysSetting),
                                     startHour: await stored(workdayStartSetting),
                                     endHour: await stored(workdayEndSetting),
                                     ranges: await stored(availabilityRangesSetting))
    }

    // What the controls show before the settings are read
    public var shownAvailabilityOptions: CalendarAvailability.Options {
        CalendarAvailability.Options(minutes: availabilityMinutesSetting.value, days: availabilityDaysSetting.value,
                                     startHour: workdayStartSetting.value, endHour: workdayEndSetting.value,
                                     ranges: availabilityRangesSetting.value)
    }

    private func stored<Value>(_ setting: StoredSetting<Value>) async -> Value {
        guard let settings = environmentSettings, let value = try? await settings.get(setting.key) else { return setting.value }
        return value
    }

    public func setAvailabilityMinutes(_ minutes: Int) async {
        await availabilityMinutesSetting.set(minutes)
        await findAvailabilityAgain()
    }

    public func setAvailabilityDays(_ days: Int) async {
        await availabilityDaysSetting.set(days)
        await findAvailabilityAgain()
    }

    public func setAvailabilityHours(start: Int, end: Int) async {
        guard (0...23).contains(start), (1...24).contains(end), start < end else { return }
        await workdayStartSetting.set(start)
        await workdayEndSetting.set(end)
        await findAvailabilityAgain()
    }

    public func setAvailabilityRanges(_ on: Bool) async {
        await availabilityRangesSetting.set(on)
        await findAvailabilityAgain()
    }

    private func findAvailabilityAgain() async {
        guard suggestion != nil || suggestionNote != nil else { return }
        await suggestTimes(for: suggestionContext ?? availabilityContext(for: nil))
    }

    public static func noFreeTimes(_ options: CalendarAvailability.Options) -> String {
        if options.minutes == 30, options.days == 5, options.startHour == 9, options.endHour == 18 { return noFreeTimes }
        return String(localized: "No free \(options.minutes)-minute times in the next \(options.days) working days.")
    }

    public func suggestionDocument(_ availability: CalendarAvailability) -> RichTextDocument? {
        availability.document(zones: availabilityZones)
    }

    public func suggestionHTML(_ availability: CalendarAvailability) -> String? {
        availability.html(zones: availabilityZones)
    }

    public func checkedText(_ availability: CalendarAvailability) -> String {
        if availability.ignoresConflicts { return String(localized: "Your calendar isn't checked.") }
        let at = availability.asOf.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone))
        return isOutOfDate(availability) ? String(localized: "Checked at \(at), so these may be out of date.")
                                         : String(localized: "Free as of \(at).")
    }

    public func isOutOfDate(_ availability: CalendarAvailability) -> Bool {
        !availability.ignoresConflicts && now().timeIntervalSince(availability.asOf) > Self.suggestionLifetime
    }

    // A click on the day view: on an offered time takes it out, elsewhere offers a meeting from there
    public func toggleOffered(at date: Date) {
        guard let shown = suggestion else { return }
        suggestion?.slots = shown.toggling(at: date, calendar: CalendarDateMentions.calendar(timeZone))
        suggestion?.isChosen = true
    }

    public func dragOffered(from: Date, to: Date) {
        guard let shown = suggestion else { return }
        suggestion?.slots = shown.dragging(from: from, to: to, calendar: CalendarDateMentions.calendar(timeZone))
        suggestion?.isChosen = true
    }

    public func offeredSpans(for day: Day) -> [CalendarDayTimeline.Span] {
        guard let shown = suggestion else { return [] }
        return shown.offered.compactMap { CalendarDayTimeline.span($0.start, $0.end, day: day.start, timeZone: timeZone) }
    }
}

extension CalendarDayTimeline {
    public static func bounds(of day: Date, timeZone: TimeZone) -> (open: Date, close: Date) {
        let calendar = CalendarDateMentions.calendar(timeZone)
        let midnight = calendar.startOfDay(for: day)
        let open = calendar.date(bySettingHour: hours.lowerBound, minute: 0, second: 0, of: midnight) ?? midnight
        let close = calendar.date(bySettingHour: hours.upperBound, minute: 0, second: 0, of: midnight)
            ?? open.addingTimeInterval(TimeInterval(hours.count) * 3_600)
        return (open, close)
    }

    public static func span(_ start: Date, _ end: Date, day: Date, timeZone: TimeZone) -> Span? {
        let (open, close) = bounds(of: day, timeZone: timeZone)
        guard end > open, start < close else { return nil }
        let length = max(close.timeIntervalSince(open), 1)
        func offset(_ date: Date) -> Double { min(max(date.timeIntervalSince(open) / length, 0), 1) }
        let top = offset(start)
        return Span(start: start, end: end, top: top, height: max(offset(end) - top, minimumHeight))
    }

    public static func date(at offset: Double, day: Date, timeZone: TimeZone) -> Date {
        let (open, close) = bounds(of: day, timeZone: timeZone)
        return open.addingTimeInterval(min(max(offset, 0), 1) * close.timeIntervalSince(open))
    }
}
