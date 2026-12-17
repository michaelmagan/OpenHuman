import Foundation
import MailFakes
import MailModel
import MailRender
import Testing
@testable import MailFeatures

private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
private let newYork = TimeZone(identifier: "America/New_York")!
private let english = Locale(identifier: "en_US")

private func at(_ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, _ tz: TimeZone = losAngeles) -> Date {
    CalendarDateMentions.calendar(tz).date(from: DateComponents(year: 2026, month: m, day: d, hour: h, minute: min))!
}

private func slot(_ m: Int, _ d: Int, _ h: Int, _ min: Int, to h2: Int, _ min2: Int) -> CalendarAvailability.Slot {
    CalendarAvailability.Slot(start: at(m, d, h, min), end: at(m, d, h2, min2))
}

private func range(_ s: CalendarAvailability.Slot, _ zone: TimeZone = losAngeles) -> String {
    CalendarAvailability.range(s.start, s.end, zone, locale: english)
}

private func offer(_ slots: [CalendarAvailability.Slot], ranges: Bool = false) -> CalendarAvailability {
    CalendarAvailability(slots: slots, asOf: at(11, 30, 9, 18), ignoresConflicts: false,
                         options: .init(ranges: ranges))
}

@Suite struct CalendarAvailabilityFormatTests {
    // Tuesday and Wednesday, December 1 and 2, 2026: Pacific and Eastern standard time
    let tuesday = slot(12, 1, 9, 0, to: 9, 30)
    let wednesday = slot(12, 2, 14, 0, to: 14, 30)

    @Test func oneZoneNamesItOnceAndDropsTheTimeItWasChecked() {
        let found = offer([tuesday, wednesday])
        #expect(found.intro(zones: [losAngeles], locale: english) == "Here are a few times that work for me (PST):")
        #expect(found.lines(zones: [losAngeles], locale: english)
                == ["Tue, Dec 1, " + range(tuesday), "Wed, Dec 2, " + range(wednesday)])
        #expect(found.text(zones: [losAngeles], locale: english)?.contains("as of") == false)
    }

    @Test func twoZonesListBothAndEachTimeIsInEveryZone() {
        let found = offer([tuesday])
        #expect(found.intro(zones: [losAngeles, newYork], locale: english)
                == "Here are a few times that work for me (PST / EST):")
        #expect(found.lines(zones: [losAngeles, newYork], locale: english)
                == ["Tue, Dec 1, " + range(tuesday) + " PST / " + range(tuesday, newYork) + " EST"])
        #expect(found.lines(zones: [losAngeles, losAngeles], locale: english) == ["Tue, Dec 1, " + range(tuesday)],
                "the same zone twice is one zone")
    }

    @Test func theAbbreviationIsTheOneForTheDate() {
        let summer = slot(7, 14, 10, 0, to: 10, 30)
        #expect(offer([summer]).intro(zones: [losAngeles], locale: english) == "Here are a few times that work for me (PDT):")
        // Daylight saving ends on Sunday, November 1, 2026: each time then says which one it is in
        let friday = slot(10, 30, 9, 0, to: 9, 30), monday = slot(11, 2, 9, 0, to: 9, 30)
        let across = offer([friday, monday])
        #expect(across.intro(zones: [losAngeles], locale: english) == "Here are a few times that work for me (PDT):")
        #expect(across.lines(zones: [losAngeles], locale: english)
                == ["Fri, Oct 30, " + range(friday) + " PDT", "Mon, Nov 2, " + range(monday) + " PST"])
    }

    @Test func aZoneWithoutAShortNameShowsItsOffsetFromGMT() throws {
        let india = try #require(TimeZone(secondsFromGMT: 5 * 3600 + 1800))
        #expect(CalendarAvailability.abbreviation(india, at: tuesday.start, locale: english) == "GMT+5:30")
        let brazil = try #require(TimeZone(secondsFromGMT: -3 * 3600))
        #expect(CalendarAvailability.abbreviation(brazil, at: tuesday.start, locale: english) == "GMT-3")
        #expect(CalendarAvailability.offsetName(try #require(TimeZone(secondsFromGMT: 0)), at: tuesday.start) == "GMT")
        #expect(offer([tuesday]).intro(zones: [losAngeles, india], locale: english)
                == "Here are a few times that work for me (PST / GMT+5:30):")
    }

    @Test func anotherZonesDayIsNamedWhenItDiffers() throws {
        let late = slot(12, 1, 17, 0, to: 17, 30)
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let line = try #require(offer([late]).lines(zones: [losAngeles, tokyo], locale: english).first)
        #expect(line.hasSuffix(" (Wed)"), "5 PM Tuesday in Los Angeles is Wednesday morning in Tokyo")
    }

    @Test func rangesJoinTimesThatTouchAndSingleTimesStaySeparate() {
        let a = slot(12, 1, 9, 0, to: 9, 30), b = slot(12, 1, 9, 30, to: 10, 0), c = slot(12, 1, 10, 30, to: 11, 0)
        #expect(offer([c, a, b], ranges: true).offered == [slot(12, 1, 9, 0, to: 10, 0), c])
        #expect(offer([c, a, b], ranges: false).offered == [a, b, c])
        #expect(CalendarAvailability.merged([a, slot(12, 1, 9, 15, to: 9, 45)], touching: false)
                == [slot(12, 1, 9, 0, to: 9, 45)], "overlapping times are always one")
        let merged = slot(12, 1, 9, 0, to: 10, 0)
        #expect(offer([a, b], ranges: true).lines(zones: [losAngeles], locale: english) == ["Tue, Dec 1, " + range(merged)])
    }

    @Test func severalTimesInADayAreGroupedUnderIt() {
        let morning = slot(12, 1, 9, 0, to: 12, 0), afternoon = slot(12, 1, 14, 0, to: 15, 30)
        let found = offer([afternoon, morning, wednesday], ranges: true)
        #expect(found.lines(zones: [losAngeles], locale: english)
                == ["Tue, Dec 1: " + range(morning) + ", " + range(afternoon), "Wed, Dec 2, " + range(wednesday)])
        #expect(found.lines(zones: [losAngeles, newYork], locale: english).first
                == "Tue, Dec 1: " + range(morning) + " PST / " + range(morning, newYork) + " EST, "
                + range(afternoon) + " PST / " + range(afternoon, newYork) + " EST")
    }

    @Test func rangeSuggestionsAreTheFreeStretchesOfTheFirstFreeDays() {
        let calendar = CalendarDateMentions.calendar(losAngeles)
        let busy = [CalendarBusyInterval(start: at(12, 1, 12), end: at(12, 1, 14)),
                    CalendarBusyInterval(start: at(12, 2, 9), end: at(12, 2, 18))]
        let found = CalendarAvailability.slots(days: [at(12, 1), at(12, 2), at(12, 3), at(12, 4)], busy: busy,
                                               now: at(12, 1, 8), calendar: calendar, ignoreConflicts: false,
                                               count: 2, options: .init(ranges: true))
        #expect(found == [slot(12, 1, 9, 0, to: 12, 0), slot(12, 1, 14, 0, to: 18, 0), slot(12, 3, 9, 0, to: 18, 0)],
                "Wednesday is busy all day, so Thursday is the second day")
        let others = CalendarAvailability.slots(days: [at(12, 1), at(12, 2), at(12, 3), at(12, 4)], busy: busy,
                                                now: at(12, 1, 8), calendar: calendar, ignoreConflicts: false,
                                                excluding: Set(found), count: 2, options: .init(ranges: true))
        #expect(others == [slot(12, 4, 9, 0, to: 18, 0)], "other times skip the stretches shown")
    }

    @Test func lengthAndWorkingHoursShapeTheTimes() {
        let calendar = CalendarDateMentions.calendar(losAngeles)
        let hour = CalendarAvailability.Options(minutes: 60, startHour: 10, endHour: 12)
        #expect(CalendarAvailability.candidates(day: at(12, 1), busy: [], now: at(12, 1, 8), calendar: calendar,
                                                ignoreConflicts: false, options: hour)
                == [slot(12, 1, 10, 0, to: 11, 0), slot(12, 1, 10, 30, to: 11, 30), slot(12, 1, 11, 0, to: 12, 0)])
        let quarter = CalendarAvailability.Options(minutes: 15, startHour: 9, endHour: 10)
        #expect(CalendarAvailability.candidates(day: at(12, 1), busy: [], now: at(12, 1, 8), calendar: calendar,
                                                ignoreConflicts: false, options: quarter).map(\.start)
                == [at(12, 1, 9), at(12, 1, 9, 15), at(12, 1, 9, 30), at(12, 1, 9, 45)])
        #expect(CalendarAvailability.days(from: at(12, 4, 8), calendar: calendar, options: .init(days: 3))
                == [at(12, 4), at(12, 7), at(12, 8)], "Friday, then Monday and Tuesday")
        #expect(CalendarAvailability.days(from: at(12, 1, 11, 30), calendar: calendar, options: hour).first == at(12, 2),
                "no hour left before noon")
        let odd = CalendarAvailability.Options(minutes: 20, startHour: 18, endHour: 9)
        #expect(odd.minutes == 30 && odd.hours == 9..<18, "unknown choices fall back to the defaults")
    }

    @Test func aClickOrDragAddsOrTakesOutTimes() {
        let calendar = CalendarDateMentions.calendar(losAngeles)
        let shown = offer([tuesday])
        #expect(shown.toggling(at: at(12, 1, 11, 10), calendar: calendar) == [tuesday, slot(12, 1, 11, 0, to: 11, 30)],
                "a click on an empty time offers a meeting from the half hour")
        #expect(shown.toggling(at: at(12, 1, 9, 10), calendar: calendar).isEmpty, "a click on an offered time takes it out")
        #expect(shown.dragging(from: at(12, 1, 13, 5), to: at(12, 1, 14, 50), calendar: calendar)
                == [tuesday, slot(12, 1, 13, 0, to: 15, 0)], "a drag offers the stretch, to the quarter hour")
        let long = offer([slot(12, 1, 9, 0, to: 12, 0)], ranges: true)
        #expect(long.dragging(from: at(12, 1, 10, 0), to: at(12, 1, 11, 0), calendar: calendar)
                == [slot(12, 1, 9, 0, to: 10, 0), slot(12, 1, 11, 0, to: 12, 0)], "a drag from an offered time cuts it")
        #expect(long.dragging(from: at(12, 1, 12, 0), to: at(12, 1, 13, 0), calendar: calendar)
                == [slot(12, 1, 9, 0, to: 13, 0)], "with ranges, a stretch that touches joins it")
    }

    @Test func theDocumentIsAnIntroAndARealList() throws {
        let found = offer([tuesday, wednesday])
        let doc = try #require(found.document(zones: [losAngeles], locale: english))
        let lines = found.lines(zones: [losAngeles], locale: english)
        #expect(doc.blocks == [.paragraph([.text("Here are a few times that work for me (PST):", [])]),
                               .list(ordered: false, items: lines.map { [.paragraph([.text($0, [])])] })])
        let html = try #require(found.html(zones: [losAngeles], locale: english))
        #expect(html.contains("<ul><li dir=\"auto\">") && html.contains("</li></ul>") && !html.contains("•"))
        #expect(found.text(zones: [losAngeles], locale: english)
                == "Here are a few times that work for me (PST):\n- " + lines[0] + "\n- " + lines[1])
        #expect(offer([]).document(zones: [losAngeles], locale: english) == nil)
    }

    @Test func zoneSearchFindsCitiesAndRegions() {
        #expect(CalendarSidebarModel.zoneMatches("new york").first == "America/New_York")
        #expect(CalendarSidebarModel.zoneMatches("London").first == "Europe/London")
        #expect(CalendarSidebarModel.zoneMatches("europe/par").contains("Europe/Paris"))
        #expect(CalendarSidebarModel.zoneMatches("  ").isEmpty)
        #expect(CalendarSidebarModel.zoneMatches("a", limit: 3).count == 3)
        #expect(CalendarSidebarModel.zoneCity("America/Los_Angeles") == "Los Angeles")
    }
}
