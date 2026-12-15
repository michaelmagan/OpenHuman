import Foundation
import Synchronization

public struct CalendarDateMention: Sendable, Hashable {
    public let date: Date
    public let hasTime: Bool
    public let duration: TimeInterval?
    public let namedTimeZone: Bool

    public init(date: Date, hasTime: Bool, duration: TimeInterval? = nil, namedTimeZone: Bool = false) {
        self.date = date
        self.hasTime = hasTime
        self.duration = duration
        self.namedTimeZone = namedTimeZone
    }
}

public struct CalendarDateSpan: Sendable, Hashable {
    public let range: NSRange
    public let words: String
    public let mention: CalendarDateMention

    public init(range: NSRange, words: String, mention: CalendarDateMention) {
        self.range = range
        self.words = words
        self.mention = mention
    }
}

public enum CalendarDateMentions {
    public static let maxMentions = 50
    public static let maxDays = 5

    private static let calendarCache = Mutex<[TimeZone: Calendar]>([:])
    private static let detectorCache = Mutex<NSDataDetector?>(nil)
    private static let timePattern = try? NSRegularExpression(
        pattern: #"\b\d{1,2}(:\d{2})?\s*([ap]\.?m\.?)(?![a-z])|\b\d{1,2}:\d{2}\b|\bnoon\b|\bmidnight\b"#,
        options: [.caseInsensitive]
    )

    private struct RawDateMatch: Sendable {
        let date: Date
        let range: NSRange
        let duration: TimeInterval
        let named: Bool
    }

    private static func rawMatches(in text: String, minWordLength: Int = 0) -> [RawDateMatch] {
        guard !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..., in: text)
        return detectorCache.withLock { cached in
            if cached == nil {
                cached = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
            }
            guard let detector = cached else { return [] }
            var raw: [RawDateMatch] = []
            detector.enumerateMatches(in: text, options: [], range: fullRange) { match, _, stop in
                guard let match, let detected = match.date, let range = Range(match.range, in: text) else { return }
                if minWordLength > 0, text[range].trimmingCharacters(in: .whitespacesAndNewlines).count < minWordLength {
                    return
                }
                raw.append(RawDateMatch(date: detected, range: match.range, duration: match.duration,
                                        named: match.timeZone != nil))
                if raw.count >= maxMentions { stop.pointee = true }
            }
            return raw
        }
    }

    public static func find(in text: String, timeZone: TimeZone) -> [CalendarDateMention] {
        let matches = rawMatches(in: text)
        guard !matches.isEmpty else { return [] }
        var out: [CalendarDateMention] = []
        out.reserveCapacity(matches.count)
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let words = String(text[range])
            let date = match.named ? match.date : rebuild(match.date, from: .current, in: timeZone)
            let duration = match.duration > 0 ? match.duration : nil
            out.append(CalendarDateMention(date: date, hasTime: mentionsTime(words), duration: duration,
                                           namedTimeZone: match.named))
        }
        return out
    }

    public static func spans(in text: String, timeZone: TimeZone) -> [CalendarDateSpan] {
        let matches = rawMatches(in: text, minWordLength: 3)
        guard !matches.isEmpty else { return [] }
        var out: [CalendarDateSpan] = []
        out.reserveCapacity(matches.count)
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let words = String(text[range])
            let date = match.named ? match.date : rebuild(match.date, from: .current, in: timeZone)
            let mention = CalendarDateMention(date: date, hasTime: mentionsTime(words),
                                              duration: match.duration > 0 ? match.duration : nil,
                                              namedTimeZone: match.named)
            out.append(CalendarDateSpan(range: match.range, words: words, mention: mention))
        }
        return out
    }

    public static func span(at location: Int, in spans: [CalendarDateSpan]) -> CalendarDateSpan? {
        spans.first { location >= $0.range.location && location <= NSMaxRange($0.range) }
    }

    public static func days(_ mentions: [CalendarDateMention], timeZone: TimeZone, today: Date,
                            limit: Int = maxDays) -> [Date] {
        let calendar = Self.calendar(timeZone)
        let starts = Set(mentions.map { calendar.startOfDay(for: $0.date) }).sorted()
        let todayStart = calendar.startOfDay(for: today)
        let upcoming = starts.filter { $0 >= todayStart }
        let past = starts.filter { $0 < todayStart }.reversed()
        return Array((upcoming + past).prefix(limit)).sorted()
    }

    public static func calendar(_ timeZone: TimeZone) -> Calendar {
        calendarCache.withLock { cache in
            if let cached = cache[timeZone] { return cached }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
            cache[timeZone] = calendar
            return calendar
        }
    }

    static func rebuild(_ date: Date, from source: TimeZone, in zone: TimeZone) -> Date {
        guard source.identifier != zone.identifier else { return date }
        let parts = calendar(source).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return calendar(zone).date(from: parts) ?? date
    }

    static func mentionsTime(_ words: String) -> Bool {
        guard let timePattern else { return false }
        return timePattern.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)) != nil
    }
}
