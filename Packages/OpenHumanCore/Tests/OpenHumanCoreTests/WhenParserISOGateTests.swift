import Foundation
import Testing
@testable import OpenHumanCore

@Suite struct WhenParserISOGateTests {
    static let tz = TimeZone(identifier: "America/Los_Angeles")!
    static let now = Date(timeIntervalSince1970: 1_791_669_600)
    let parser = WhenParser(timeZone: tz)

    static let isoInputs = [
        "2026-10-12", "2026-10-12 09:30", "2026-10-12T09:30", "2026-10-12T09:30:15",
        "2026-10-12T09:00:00Z", "2026-10-12T11:00:00+02:00", "2026-10-12T09:00:00.250Z",
        "2026-10-12T02:00:00-07:00", "2026-03-08 02:30", "2026-11-01 01:30", "2028-02-29",
        "2026-13-01", "2026-02-30",
    ]

    static let phrases = [
        "now", "+2h", "+30m", "in 90 min", "in 2 hours", "tomorrow", "tomorrow 8am", "Tomorrow at 8:30 PM",
        "tonight", "later today", "next week", "this weekend", "5pm", "9:30", "mon 9am", "dec 1 2027",
        "1 dec", "15 dec", "tomorrow 19", "soonish", "12/1", "1.12.", "+5 parsecs", "",
    ]

    @Test(arguments: isoInputs)
    func isoShapedInputStillReachesTheISOParser(_ input: String) {
        #expect(WhenParser.mightBeISODate(input))
    }

    @Test(arguments: phrases)
    func typedPhrasesSkipTheFormatterAndNothingIsLost(_ input: String) {
        #expect(!WhenParser.mightBeISODate(input))
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            #expect(formatter.date(from: input) == nil, "the formatter would have accepted \(input)")
        }
    }

    static let internetDateTimes = [
        "2026-10-12T09:00:00Z", "2026-10-12T11:00:00+02:00", "2026-10-12T09:00:00.250Z", "2026-10-12T02:00:00-07:00",
    ]

    @Test(arguments: internetDateTimes)
    func internetDateTimesMatchFoundation(_ input: String) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = input.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        let expected = try #require(formatter.date(from: input))
        #expect(try parser.parse(input, now: Self.now) == expected)
    }

    @Test func fractionalSecondsAreKept() throws {
        let date = try parser.parse("2026-10-12T09:00:00.250Z", now: Self.now)
        #expect(date == Date(timeIntervalSince1970: 1_791_795_600.25))
    }

    @Test func dashOnlyAfterAPhraseDoesNotTriggerTheISOPath() {
        #expect(!WhenParser.mightBeISODate("tomorrow - 9am"))
        #expect(WhenParser.mightBeISODate("2026\u{2011}10\u{2011}12"))
    }
}
