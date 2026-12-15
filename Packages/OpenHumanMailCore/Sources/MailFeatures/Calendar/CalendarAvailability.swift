import Foundation
import MailModel
import MailRender

public struct CalendarAvailability: Sendable, Hashable {
    public struct Slot: Sendable, Hashable {
        public let start: Date
        public let end: Date

        public init(start: Date, end: Date) {
            self.start = start
            self.end = end
        }

        public var duration: TimeInterval { end.timeIntervalSince(start) }

        public func contains(_ date: Date) -> Bool { start <= date && date < end }
    }

    // What the person chose in the sidebar: how long a meeting is, how far ahead, which hours, and whether free
    // times that touch are offered as one range
    public struct Options: Sendable, Hashable {
        public var minutes: Int
        public var days: Int
        public var startHour: Int
        public var endHour: Int
        public var ranges: Bool

        public init(minutes: Int = 30, days: Int = 5, startHour: Int = 9, endHour: Int = 18, ranges: Bool = false) {
            self.minutes = Self.minuteChoices.contains(minutes) ? minutes : 30
            self.days = min(max(days, 1), 14)
            if (0...23).contains(startHour), (1...24).contains(endHour), startHour < endHour {
                self.startHour = startHour
                self.endHour = endHour
            } else {
                self.startHour = 9
                self.endHour = 18
            }
            self.ranges = ranges
        }

        public static let minuteChoices = [15, 30, 45, 60]
        public static let dayChoices = [3, 5, 10]
        public static let standard = Options()

        public var length: TimeInterval { TimeInterval(minutes * 60) }
        public var hours: Range<Int> { startHour..<endHour }
        // Starts fall on the quarter hour for 15-minute meetings and on the half hour otherwise
        public var step: TimeInterval { min(length, 30 * 60) }
    }

    public var slots: [Slot]
    public var asOf: Date
    public var ignoresConflicts: Bool
    public var options: Options
    public var busy: [CalendarBusyInterval]
    // Set once the person adds or takes out a time on the day, so the times are not found again over their choice
    public var isChosen = false

    public init(slots: [Slot], asOf: Date, ignoresConflicts: Bool, options: Options = .standard,
                busy: [CalendarBusyInterval] = []) {
        self.slots = slots
        self.asOf = asOf
        self.ignoresConflicts = ignoresConflicts
        self.options = options
        self.busy = busy
    }

    public static let slotLength: TimeInterval = 30 * 60
    public static let slotCount = 3
    public static let workingDays = 5
    public static let rangesPerDay = 3

    public static func days(from now: Date, calendar: Calendar, options: Options = .standard) -> [Date] {
        var out: [Date] = []
        var day = calendar.startOfDay(for: now)
        let todayClose = calendar.date(bySettingHour: options.endHour % 24, minute: 0, second: 0, of: day)
            .map { options.endHour == 24 ? $0.addingTimeInterval(86_400) : $0 } ?? day
        if now.addingTimeInterval(options.length) > todayClose, let next = calendar.date(byAdding: .day, value: 1, to: day) {
            day = next
        }
        var guardCount = 0
        while out.count < options.days, guardCount < options.days * 2 + 7 {
            if !calendar.isDateInWeekend(day) { out.append(day) }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
            guardCount += 1
        }
        return out
    }

    static func window(of day: Date, calendar: Calendar, options: Options) -> Slot? {
        guard let open = calendar.date(bySettingHour: options.startHour, minute: 0, second: 0, of: day) else { return nil }
        let close: Date?
        if options.endHour == 24 {
            close = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: day))
        } else {
            close = calendar.date(bySettingHour: options.endHour, minute: 0, second: 0, of: day)
        }
        guard let close, close > open else { return nil }
        return Slot(start: open, end: close)
    }

    private static func normalizedBusy(_ busy: [CalendarBusyInterval]) -> [CalendarBusyInterval] {
        guard !busy.isEmpty else { return [] }
        let sorted = busy.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var merged: [CalendarBusyInterval] = []
        merged.reserveCapacity(sorted.count)
        for interval in sorted {
            if let last = merged.last, interval.start <= last.end {
                if interval.end > last.end {
                    merged[merged.count - 1] = CalendarBusyInterval(start: last.start, end: interval.end)
                }
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    // Every meeting-length time in the day's hours that starts on the step and is still ahead
    static func candidates(day: Date, busy: [CalendarBusyInterval], now: Date, calendar: Calendar, ignoreConflicts: Bool,
                           options: Options) -> [Slot] {
        candidates(day: day, mergedBusy: ignoreConflicts ? [] : normalizedBusy(busy), now: now, calendar: calendar,
                   ignoreConflicts: ignoreConflicts, options: options)
    }

    private static func candidates(day: Date, mergedBusy: [CalendarBusyInterval], now: Date, calendar: Calendar,
                                   ignoreConflicts: Bool, options: Options) -> [Slot] {
        guard let window = window(of: day, calendar: calendar, options: options) else { return [] }
        let length = options.length
        let step = options.step
        var start = window.start
        if now > start {
            let steps = (now.timeIntervalSince(start) / step).rounded(.up)
            start = start.addingTimeInterval(steps * step)
            while start < now { start = start.addingTimeInterval(step) }
        }
        guard start.addingTimeInterval(length) <= window.end else { return [] }
        var out: [Slot] = []
        if ignoreConflicts || mergedBusy.isEmpty {
            while start.addingTimeInterval(length) <= window.end {
                out.append(Slot(start: start, end: start.addingTimeInterval(length)))
                start = start.addingTimeInterval(step)
            }
            return out
        }
        // Binary search to first busy interval ending after `start`
        var lo = 0, hi = mergedBusy.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if mergedBusy[mid].end <= start { lo = mid + 1 } else { hi = mid }
        }
        var busyIndex = lo
        while start.addingTimeInterval(length) <= window.end {
            let end = start.addingTimeInterval(length)
            while busyIndex < mergedBusy.count && mergedBusy[busyIndex].end <= start {
                busyIndex += 1
            }
            let clash = busyIndex < mergedBusy.count && mergedBusy[busyIndex].start < end
            if !clash { out.append(Slot(start: start, end: end)) }
            start = start.addingTimeInterval(step)
        }
        return out
    }

    public static func slots(days: [Date], busy: [CalendarBusyInterval], now: Date, calendar: Calendar,
                             ignoreConflicts: Bool, excluding: Set<Slot> = [], count: Int = slotCount,
                             options: Options = .standard) -> [Slot] {
        let mergedBusy = ignoreConflicts ? [] : normalizedBusy(busy)
        if options.ranges {
            return ranges(days: days, mergedBusy: mergedBusy, now: now, calendar: calendar,
                          ignoreConflicts: ignoreConflicts, excluding: excluding, count: count, options: options)
        }
        let excludedMerged = excluding.isEmpty ? [] : merged(Array(excluding), touching: false)
        let perDay = days.map { day -> [Slot] in
            let found = candidates(day: day, mergedBusy: mergedBusy, now: now, calendar: calendar,
                                   ignoreConflicts: ignoreConflicts, options: options)
            guard !excludedMerged.isEmpty else { return found }
            var excIndex = 0
            return found.filter { slot in
                while excIndex < excludedMerged.count && excludedMerged[excIndex].end <= slot.start {
                    excIndex += 1
                }
                return !(excIndex < excludedMerged.count && excludedMerged[excIndex].start < slot.end)
            }
        }
        var picked = perDay.compactMap(\.first).prefix(count).map { $0 }
        if picked.count < count {
            let pickedSet = Set(picked)
            let rest = perDay.flatMap { $0 }.filter { !pickedSet.contains($0) }.sorted { $0.start < $1.start }
            picked += rest.prefix(count - picked.count)
        }
        return picked.sorted { $0.start < $1.start }
    }

    // The free stretches of the first days that have any, each at least a meeting long
    static func ranges(days: [Date], busy: [CalendarBusyInterval], now: Date, calendar: Calendar, ignoreConflicts: Bool,
                       excluding: Set<Slot>, count: Int, options: Options) -> [Slot] {
        ranges(days: days, mergedBusy: ignoreConflicts ? [] : normalizedBusy(busy), now: now, calendar: calendar,
               ignoreConflicts: ignoreConflicts, excluding: excluding, count: count, options: options)
    }

    private static func ranges(days: [Date], mergedBusy: [CalendarBusyInterval], now: Date, calendar: Calendar,
                               ignoreConflicts: Bool, excluding: Set<Slot>, count: Int, options: Options) -> [Slot] {
        var out: [Slot] = []
        var daysUsed = 0
        for day in days where daysUsed < count {
            let free = merged(candidates(day: day, mergedBusy: mergedBusy, now: now, calendar: calendar,
                                         ignoreConflicts: ignoreConflicts, options: options), touching: true)
            guard let firstStart = free.first?.start, let lastEnd = free.last?.end else { continue }
            var left = free
            if !excluding.isEmpty {
                for skipped in excluding where skipped.start < lastEnd && skipped.end > firstStart {
                    left = removing(skipped, from: left)
                    if left.isEmpty { break }
                }
            }
            let windows = left.filter { $0.duration >= options.length }.prefix(rangesPerDay)
            guard !windows.isEmpty else { continue }
            out += windows
            daysUsed += 1
        }
        return out
    }

    // Sorted, overlapping times joined; with touching, also times that end where the next starts
    public static func merged(_ slots: [Slot], touching: Bool) -> [Slot] {
        var out: [Slot] = []
        for slot in slots.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) where slot.end > slot.start {
            if let last = out.last, touching ? slot.start <= last.end : slot.start < last.end {
                out[out.count - 1] = Slot(start: last.start, end: max(last.end, slot.end))
            } else {
                out.append(slot)
            }
        }
        return out
    }

    public static func adding(_ slot: Slot, to slots: [Slot], ranges: Bool) -> [Slot] {
        merged(slots + [slot], touching: ranges)
    }

    public static func removing(_ span: Slot, from slots: [Slot]) -> [Slot] {
        slots.flatMap { slot -> [Slot] in
            guard span.start < slot.end, span.end > slot.start else { return [slot] }
            var pieces: [Slot] = []
            if slot.start < span.start { pieces.append(Slot(start: slot.start, end: span.start)) }
            if span.end < slot.end { pieces.append(Slot(start: span.end, end: slot.end)) }
            return pieces
        }
    }

    // A click on an offered time takes it out; a click elsewhere offers a meeting from there
    public func toggling(at date: Date, calendar: Calendar) -> [Slot] {
        if let hit = slots.first(where: { $0.contains(date) }) {
            return slots.filter { $0 != hit }
        }
        let start = Self.snapped(date, step: options.step, calendar: calendar)
        return Self.adding(Slot(start: start, end: start.addingTimeInterval(options.length)), to: slots,
                           ranges: options.ranges)
    }

    // A drag that starts on an offered time takes the dragged stretch out; one that starts elsewhere offers it
    public func dragging(from: Date, to: Date, calendar: Calendar) -> [Slot] {
        let quarter: TimeInterval = 15 * 60
        let low = Self.snapped(min(from, to), step: quarter, calendar: calendar)
        var high = Self.snapped(max(from, to), step: quarter, calendar: calendar, up: true)
        if high <= low { high = low.addingTimeInterval(options.length) }
        let span = Slot(start: low, end: high)
        if slots.contains(where: { $0.contains(from) }) { return Self.removing(span, from: slots) }
        return Self.adding(span, to: slots, ranges: options.ranges)
    }

    static func snapped(_ date: Date, step: TimeInterval, calendar: Calendar, up: Bool = false) -> Date {
        let midnight = calendar.startOfDay(for: date)
        let into = date.timeIntervalSince(midnight) / step
        return midnight.addingTimeInterval((up ? into.rounded(.up) : into.rounded(.down)) * step)
    }

    // What the email offers: overlapping times joined, and touching ones too when ranges are on
    public var offered: [Slot] { Self.merged(slots, touching: options.ranges) }

    public func intro(zones: [TimeZone], locale: Locale = .autoupdatingCurrent) -> String {
        let at = offered.first?.start ?? asOf
        let names = Self.unique(zones).map { Self.abbreviation($0, at: at, locale: locale) }.joined(separator: " / ")
        return String(localized: "Here are a few times that work for me (\(names)):")
    }

    // One line a day, its times after the date; each time in every zone when there is more than one
    public func lines(zones: [TimeZone], locale: Locale = .autoupdatingCurrent) -> [String] {
        let zones = Self.unique(zones)
        guard let first = zones.first else { return [] }
        let calendar = CalendarDateMentions.calendar(first)
        let shown = offered
        let introAt = shown.first?.start ?? asOf
        let introAbbreviation = Self.abbreviation(first, at: introAt, locale: locale)
        // Abbreviations go on each time when there are several zones, or when one zone changes, such as PST to PDT
        let labelled = zones.count > 1 || shown.contains { slot in
            Self.abbreviation(first, at: slot.start, locale: locale) != introAbbreviation
        }
        let dayStyle = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: first)
            .weekday(.abbreviated).month(.abbreviated).day()
        let zoneStyles = zones.map { zone -> (zone: TimeZone, calendar: Calendar,
                                              rangeStyle: Date.IntervalFormatStyle, weekdayStyle: Date.FormatStyle) in
            let cal = zone == first ? calendar : CalendarDateMentions.calendar(zone)
            let rangeStyle = Date.IntervalFormatStyle(date: .omitted, time: .shortened, locale: locale,
                                                      calendar: cal, timeZone: zone)
            let weekdayStyle = Date.FormatStyle(locale: locale, calendar: cal, timeZone: zone).weekday(.abbreviated)
            return (zone, cal, rangeStyle, weekdayStyle)
        }
        var groups: [(day: Date, slots: [Slot])] = []
        for slot in shown {
            let day = calendar.startOfDay(for: slot.start)
            if let last = groups.last, last.day == day {
                groups[groups.count - 1].slots.append(slot)
            } else {
                groups.append((day, [slot]))
            }
        }
        return groups.map { group in
            let times = group.slots.map { slot in
                let firstDay = zones.count > 1 ? calendar.dateComponents([.year, .month, .day], from: slot.start) : nil
                return zoneStyles.map { entry in
                    var piece = (slot.start..<max(slot.start, slot.end)).formatted(entry.rangeStyle)
                    if labelled { piece += " " + Self.abbreviation(entry.zone, at: slot.start, locale: locale) }
                    if entry.zone != first, let firstDay,
                       entry.calendar.dateComponents([.year, .month, .day], from: slot.start) != firstDay {
                        piece += " (" + slot.start.formatted(entry.weekdayStyle) + ")"
                    }
                    return piece
                }.joined(separator: " / ")
            }
            let date = group.day.formatted(dayStyle)
            return group.slots.count == 1 ? date + ", " + times[0] : date + ": " + times.joined(separator: ", ")
        }
    }

    static func sameDay(_ date: Date, _ a: TimeZone, _ b: TimeZone) -> Bool {
        let one = CalendarDateMentions.calendar(a).dateComponents([.year, .month, .day], from: date)
        let two = CalendarDateMentions.calendar(b).dateComponents([.year, .month, .day], from: date)
        return one == two
    }

    // The intro, then a bulleted list: a real list in the composer, <ul> in the HTML and "- " in the text part
    public func document(zones: [TimeZone], locale: Locale = .autoupdatingCurrent) -> RichTextDocument? {
        let lines = lines(zones: zones, locale: locale)
        guard !lines.isEmpty else { return nil }
        return RichTextDocument(blocks: [
            .paragraph([.text(intro(zones: zones, locale: locale), [])]),
            .list(ordered: false, items: lines.map { [.paragraph([.text($0, [])])] }),
        ])
    }

    public func text(zones: [TimeZone], locale: Locale = .autoupdatingCurrent) -> String? {
        document(zones: zones, locale: locale).map { ComposeSerializer.plainText($0, signature: nil) }
    }

    public func html(zones: [TimeZone], locale: Locale = .autoupdatingCurrent) -> String? {
        document(zones: zones, locale: locale).map { ComposeSerializer.html($0, signature: nil) }
    }

    static func unique(_ zones: [TimeZone]) -> [TimeZone] {
        var seen: Set<String> = []
        return zones.filter { seen.insert($0.identifier).inserted }
    }

    public static func range(_ start: Date, _ end: Date, _ zone: TimeZone, locale: Locale = .autoupdatingCurrent) -> String {
        (start..<max(start, end)).formatted(Date.IntervalFormatStyle(date: .omitted, time: .shortened, locale: locale,
                                                                     calendar: CalendarDateMentions.calendar(zone),
                                                                     timeZone: zone))
    }

    // The short name for that date, such as PST or PDT; "GMT+9" where the locale has none
    public static func abbreviation(_ zone: TimeZone, at date: Date, locale: Locale = .autoupdatingCurrent) -> String {
        let style: NSTimeZone.NameStyle = zone.isDaylightSavingTime(for: date) ? .shortDaylightSaving : .shortStandard
        let name = zone.localizedName(for: style, locale: locale)?.trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty || name.contains(where: \.isNumber) ? offsetName(zone, at: date) : name
    }

    public static func offsetName(_ zone: TimeZone, at date: Date) -> String {
        let seconds = zone.secondsFromGMT(for: date)
        guard seconds != 0 else { return "GMT" }
        let sign = seconds < 0 ? "-" : "+"
        let hours = abs(seconds) / 3600, minutes = abs(seconds) % 3600 / 60
        return minutes == 0 ? "GMT\(sign)\(hours)"
            : (minutes < 10 ? "GMT\(sign)\(hours):0\(minutes)" : "GMT\(sign)\(hours):\(minutes)")
    }
}
