import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
private let newYork = TimeZone(identifier: "America/New_York")!
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
private let utc = TimeZone(identifier: "UTC")!

private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, _ zone: TimeZone = losAngeles) -> Date {
    CalendarDateMentions.calendar(zone).date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
}

@Suite("Calendar hot-path parity and hardening")
struct CalendarHotPathHardeningTests {
    @Test func availabilityMatchesReferenceAcrossOverlappingBusyAndExclusions() {
        let calendar = CalendarDateMentions.calendar(losAngeles)
        let days = (1...5).map { date(2026, 12, $0) }
        let busy = [
            CalendarBusyInterval(start: date(2026, 12, 1, 10, 0), end: date(2026, 12, 1, 11, 30)),
            CalendarBusyInterval(start: date(2026, 12, 1, 9, 0), end: date(2026, 12, 1, 10, 15)),
            CalendarBusyInterval(start: date(2026, 12, 1, 14, 0), end: date(2026, 12, 1, 14, 0)), // zero-length
            CalendarBusyInterval(start: date(2026, 12, 2, 9, 0), end: date(2026, 12, 2, 18, 0)),
            CalendarBusyInterval(start: date(2026, 12, 3, 12, 15), end: date(2026, 12, 3, 13, 45)),
        ]
        let now = date(2026, 12, 1, 9, 10)
        let options = CalendarAvailability.Options(minutes: 30, days: 5, startHour: 9, endHour: 18, ranges: false)

        let day1 = CalendarAvailability.candidates(day: days[0], busy: busy, now: now, calendar: calendar,
                                                   ignoreConflicts: false, options: options)
        #expect(day1.first == CalendarAvailability.Slot(start: date(2026, 12, 1, 11, 30), end: date(2026, 12, 1, 12, 0)))
        #expect(day1.allSatisfy { slot in !busy.contains { $0.end > $0.start && $0.start < slot.end && $0.end > slot.start } })

        let ignored = CalendarAvailability.candidates(day: days[0], busy: busy, now: now, calendar: calendar,
                                                      ignoreConflicts: true, options: options)
        #expect(ignored.first == CalendarAvailability.Slot(start: date(2026, 12, 1, 9, 30), end: date(2026, 12, 1, 10, 0)))

        let excluded: Set<CalendarAvailability.Slot> = [
            CalendarAvailability.Slot(start: date(2026, 12, 1, 11, 30), end: date(2026, 12, 1, 12, 0)),
            CalendarAvailability.Slot(start: date(2026, 12, 3, 9, 0), end: date(2026, 12, 3, 9, 30)),
        ]
        let picked = CalendarAvailability.slots(days: days, busy: busy, now: now, calendar: calendar,
                                                ignoreConflicts: false, excluding: excluded, count: 4, options: options)
        #expect(picked.count == 4)
        #expect(picked[0].start == date(2026, 12, 1, 12, 0))
        #expect(picked[1].start == date(2026, 12, 3, 9, 30))

        let rangeOptions = CalendarAvailability.Options(minutes: 30, days: 5, startHour: 9, endHour: 18, ranges: true)
        let stretches = CalendarAvailability.slots(days: days, busy: busy, now: now, calendar: calendar,
                                                   ignoreConflicts: false, excluding: excluded, count: 2,
                                                   options: rangeOptions)
        #expect(stretches.first == CalendarAvailability.Slot(start: date(2026, 12, 1, 12, 0), end: date(2026, 12, 1, 18, 0)))
    }

    @Test func availabilityOffsetNameFormatsZeroPositiveNegativeAndHalfHours() throws {
        #expect(CalendarAvailability.offsetName(try #require(TimeZone(secondsFromGMT: 0)), at: date(2026, 12, 1)) == "GMT")
        #expect(CalendarAvailability.offsetName(try #require(TimeZone(secondsFromGMT: 5 * 3600 + 1800)), at: date(2026, 12, 1)) == "GMT+5:30")
        #expect(CalendarAvailability.offsetName(try #require(TimeZone(secondsFromGMT: -3 * 3600 - 300)), at: date(2026, 12, 1)) == "GMT-3:05")
        #expect(CalendarAvailability.offsetName(try #require(TimeZone(secondsFromGMT: 9 * 3600)), at: date(2026, 12, 1)) == "GMT+9")
    }

    @Test func monthAndTimeGridBucketingMatchesNaiveOverlapScan() {
        let calendar = CalendarDateMentions.calendar(losAngeles)
        let period = CalendarPeriod.containing(date(2026, 12, 15), kind: .month, calendar: calendar)
        var events: [CalendarEvent] = []
        for index in 0..<180 {
            let dayOffset = (index % 35) - 2
            let start = calendar.date(byAdding: .day, value: dayOffset, to: period.start)!
                .addingTimeInterval(TimeInterval((index % 10 + 8) * 3_600))
            let duration: TimeInterval = index % 17 == 0 ? 0 : (index % 11 == 0 ? 36 * 3_600 : 3_600)
            events.append(CalendarEvent(id: "e-\(index)", title: "Event \(index)", start: start,
                                        end: start.addingTimeInterval(duration), isAllDay: index % 13 == 0,
                                        account: index % 2 == 0 ? "a@example.test" : "b@example.test"))
        }
        // Add an event entirely before and entirely after the period
        events.append(CalendarEvent(id: "before", title: "Before", start: date(2026, 1, 1, 10), end: date(2026, 1, 1, 11)))
        events.append(CalendarEvent(id: "after", title: "After", start: date(2027, 6, 1, 10), end: date(2027, 6, 1, 11)))

        let now = date(2026, 12, 15, 11)
        let monthGrid = CalendarMonthGrid(period: period, events: events, timeZone: losAngeles, now: now)
        let cells = monthGrid.weeks.flatMap { $0 }
        #expect(cells.count == period.days.count)
        for cell in cells {
            let next = CalendarTimeGrid.nextMidnight(after: cell.day, calendar: calendar)
            let expected = events.filter { $0.overlaps(from: cell.day, to: next) }.sorted { a, b in
                if CalendarTimeGrid.belongsInAllDayRow(a) != CalendarTimeGrid.belongsInAllDayRow(b) {
                    return CalendarTimeGrid.belongsInAllDayRow(a)
                }
                return a.start != b.start ? a.start < b.start : a.id < b.id
            }
            #expect(cell.events == Array(expected.prefix(CalendarMonthGrid.shownPerCell)))
            #expect(cell.more == max(expected.count - CalendarMonthGrid.shownPerCell, 0))
        }

        // Verify non-consecutive days in CalendarTimeGrid
        let nonConsecutive = [date(2026, 12, 1), date(2026, 12, 4)]
        let grid = CalendarTimeGrid(days: nonConsecutive, events: events, timeZone: losAngeles, now: now)
        for (dayIndex, day) in nonConsecutive.enumerated() {
            let next = CalendarTimeGrid.nextMidnight(after: day, calendar: calendar)
            let expectedTimed = Set(events.filter {
                !CalendarTimeGrid.belongsInAllDayRow($0) && $0.overlaps(from: day, to: next)
            }.map(\.id))
            let actualTimed = Set(grid.blocks.filter { $0.dayIndex == dayIndex }.map(\.event.id))
            #expect(actualTimed == expectedTimed)
        }
    }

    @Test func dragStateHandlesZeroNegativeAndNonFiniteDimensionsWithoutCrashing() {
        #expect(CalendarDragState.snapped(50, hourHeight: 0) == 0)
        #expect(CalendarDragState.snapped(50, hourHeight: -60) == 0)
        #expect(CalendarDragState.snapped(.nan, hourHeight: 60) == 0)
        #expect(CalendarDragState.snapped(.infinity, hourHeight: 60) == 0)
        #expect(CalendarDragState.quarters(50, hourHeight: 0) == 0)
        #expect(CalendarDragState.quarters(.nan, hourHeight: 60) == 0)
        #expect(CalendarDragState.quarters(.infinity, hourHeight: 60) == 0)
        #expect(CalendarDragState.proposal(translation: CGSize(width: CGFloat.infinity, height: CGFloat.nan), kind: .move,
                                           hourHeight: 0, columnWidth: 0) == .init(dayDelta: 0, quarterDelta: 0))
        #expect(CalendarDragState.quarters(1e30, hourHeight: 1) == Int.max)
        #expect(CalendarDragState.quarters(-1e30, hourHeight: 1) == Int.min)
        #expect(CalendarDragState.proposal(translation: CGSize(width: 1e30, height: -1e30), kind: .move,
                                           hourHeight: 1, columnWidth: 1) == .init(dayDelta: Int.max, quarterDelta: Int.min))
        #expect(CalendarDragState.quarters(30, hourHeight: 60) == 2)
    }

    @Test func icsParserHardensMalformedTimestampsAndOversizedInput() {
        #expect(ICSParser.Wall("20260501T1000-5") == nil)
        #expect(ICSParser.Wall("-20260501") == nil)
        #expect(ICSParser.Wall("2026Z05Z01") == nil)
        #expect(ICSParser.Wall("20260501T100000Z") == ICSParser.Wall(year: 2026, month: 5, day: 1, hour: 10, minute: 0, second: 0))
        #expect(ICSParser.Wall("20260501") == ICSParser.Wall(year: 2026, month: 5, day: 1))

        let hugeNotes = String(repeating: "\n", count: 2_000) + "Agenda" + String(repeating: "\n", count: 2_000) + "End"
        #expect(InviteCardBuilder.cleanNotes(hugeNotes) == "Agenda\n\nEnd")

        let padding = String(repeating: "X-PAD:1234567890\r\n", count: 40_000)
        let oversized = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:big@test\r\nDTSTART:20261201T100000Z\r\nEND:VEVENT\r\n\(padding)END:VCALENDAR"
        let invite = ICSParser.parse(oversized, defaultZone: utc)
        #expect(invite?.uid == "big@test")
    }

    @Test func eventDetailsSummaryCountsAllResponsesInOnePass() {
        let guests = [
            CalendarEventDetails.Guest(email: "a@test", name: nil, isOptional: false, isMe: false, response: .accepted),
            CalendarEventDetails.Guest(email: "b@test", name: nil, isOptional: false, isMe: false, response: .accepted),
            CalendarEventDetails.Guest(email: "c@test", name: nil, isOptional: false, isMe: false, response: .tentative),
            CalendarEventDetails.Guest(email: "d@test", name: nil, isOptional: false, isMe: false, response: .declined),
            CalendarEventDetails.Guest(email: "e@test", name: nil, isOptional: false, isMe: false, response: .needsAction),
        ]
        #expect(CalendarEventDetails.summary(guests) == "5 guests · 2 yes, 1 maybe, 1 no, 1 not answered")
    }

    @Test func calendarColorIndexASCIIFastPathMatchesUnicodeFallback() {
        for name in ["Work", "WORK", "user@example.com", "USER@EXAMPLE.COM", "Calendar-1"] {
            let ascii = CalendarDayTimeline.colorIndex(forCalendar: name)
            let lowered = CalendarDayTimeline.colorIndex(forCalendar: name.lowercased())
            #expect(ascii == lowered)
        }
        #expect(CalendarDayTimeline.colorIndex(forCalendar: "Café") == CalendarDayTimeline.colorIndex(forCalendar: "café"))
    }

    @Test func dateMentionsAndSchedulingProposalCachesStayDeterministicAcrossRepeatedCalls() {
        let calLA = CalendarDateMentions.calendar(losAngeles)
        let calNY = CalendarDateMentions.calendar(newYork)
        #expect(calLA.timeZone == losAngeles)
        #expect(calNY.timeZone == newYork)

        let text = "How about Tuesday at 2pm PT or Wednesday morning? Let's meet at 3:30pm!"
        let sentAt = date(2026, 12, 1, 9, 0)
        let first = SchedulingProposalParser.find(in: text, sentAt: sentAt, authorZone: losAngeles, now: sentAt)
        let second = SchedulingProposalParser.find(in: text, sentAt: sentAt, authorZone: losAngeles, now: sentAt)
        #expect(!first.isEmpty)
        #expect(first == second)
        #expect(SchedulingProposalParser.asksAboutTime(text))
        #expect(CalendarDateMentions.mentionsTime("at 3:30 PM"))
        #expect(CalendarDateMentions.mentionsTime("noon"))
        #expect(!CalendarDateMentions.mentionsTime("Tuesday"))
        #expect(CalendarEventDraftBuilder.title("Re: Fwd[2]: Re: Standup") == "Standup")
        #expect(CalendarEventDraftBuilder.isAutomated("no-reply@example.test"))
        #expect(!CalendarEventDraftBuilder.isAutomated("alex@example.test"))
    }

    @MainActor
    @Test func eventStoreRangeFilteringAndAllDayTimeZoneShiftRemainExact() async {
        let store = CalendarEventStore(timeZone: losAngeles)
        let windowStart = date(2026, 11, 1)
        let windowEnd = date(2027, 2, 1)
        var records: [CalendarEventRecord] = []
        for day in 1...60 {
            let start = date(2026, 11, 1, 10).addingTimeInterval(TimeInterval(day * 86_400))
            let event = CalendarEvent(id: "timed-\(day)", title: "Timed \(day)", start: start,
                                      end: start.addingTimeInterval(3_600))
            records.append(CalendarEventRecord(event: event, readIn: losAngeles))
        }
        // All-day event stored in LA for Dec 10; when switching store to Tokyo, Dec 10 in Tokyo overlaps Dec 10 JST
        let allDayStart = date(2026, 12, 10, 0, 0, losAngeles)
        let allDayEnd = date(2026, 12, 11, 0, 0, losAngeles)
        let allDay = CalendarEvent(id: "allday-dec10", title: "Holiday", start: allDayStart, end: allDayEnd, isAllDay: true)
        records.append(CalendarEventRecord(event: allDay, readIn: losAngeles))

        let provider = WindowStubCalendar(records: records)
        let key = CalendarEventStore.key(for: provider)
        await store.fill(key, provider: provider, window: DateInterval(start: windowStart, end: windowEnd),
                         now: date(2026, 12, 1))

        let dec10LA = store.events(key, from: date(2026, 12, 10, 0, 0, losAngeles),
                                   to: date(2026, 12, 11, 0, 0, losAngeles))
        #expect(dec10LA?.contains { $0.id == "allday-dec10" } == true)

        store.timeZone = tokyo
        let dec10Tokyo = store.events(key, from: date(2026, 12, 10, 0, 0, tokyo),
                                      to: date(2026, 12, 11, 0, 0, tokyo))
        #expect(dec10Tokyo?.contains { $0.id == "allday-dec10" } == true)

        // Unsorted covered ranges still evaluate identically
        let r1 = CalendarCoveredRange(start: date(2026, 12, 1), end: date(2026, 12, 10), fetchedAt: date(2026, 12, 1))
        let r2 = CalendarCoveredRange(start: date(2026, 12, 10), end: date(2026, 12, 20), fetchedAt: date(2026, 12, 1))
        #expect(CalendarEventStore.covers([r2, r1], from: date(2026, 12, 2), to: date(2026, 12, 19)))
    }

    @MainActor
    @Test func sidebarAndWindowModelsUnregisterStoreObserversOnDeinit() {
        let corpus = FakeCorpus.rich(threadCount: 2, now: date(2026, 12, 1))
        let calendar = FakeCalendar()
        let env = AppEnvironment.fake(corpus: corpus, options: .init(remoteAck: .immediate),
                                      featureFlags: FeatureFlags(), calendar: calendar)
        let before = env.calendarEvents.observerCount
        func createAndCountObservers() -> Int {
            let sidebar = CalendarSidebarModel(environment: env, provider: calendar)
            let window = CalendarWindowModel(environment: env, sidebar: sidebar)
            return withExtendedLifetime((sidebar, window)) {
                env.calendarEvents.observerCount
            }
        }
        #expect(createAndCountObservers() == before + 2)
        #expect(env.calendarEvents.observerCount == before)
    }
}

private final class WindowStubCalendar: CalendarProviding, Sendable {
    let info = CalendarProviderInfo(name: "Google Calendar", account: "stub@example.test")
    let records: [CalendarEventRecord]

    init(records: [CalendarEventRecord]) {
        self.records = records
    }

    func events(from: Date, to: Date) async throws -> [CalendarEvent] {
        records.map(\.event).filter { $0.overlaps(from: from, to: to) }
    }

    func freeBusy(from: Date, to: Date) async throws -> CalendarFreeBusy {
        CalendarFreeBusy(busy: [])
    }

    func createEvent(_ draft: CalendarEventDraft) async throws -> CalendarEvent {
        throw CalendarError.notConfigured
    }

    func eventWindow(from: Date, to: Date) async throws -> CalendarEventWindow {
        CalendarEventWindow(records: records, syncToken: "t1", isComplete: true)
    }
}
