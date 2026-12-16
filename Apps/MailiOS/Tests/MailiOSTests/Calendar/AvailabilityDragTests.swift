import Foundation
import MailFeatures
import MailModel
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct AvailabilityDragTests {
    static let zone = PhoneCalendarFixture.zone
    static let day = PhoneCalendarFixture.date(12, 16)
    static let options = CalendarAvailability.Options(minutes: 30, days: 5, startHour: 9, endHour: 12, ranges: true)
    static let step: TimeInterval = 30 * 60

    static func time(_ hour: Int, _ minute: Int = 0) -> Date { PhoneCalendarFixture.date(12, 16, hour, minute) }

    static func rows(offered: [CalendarAvailability.Slot] = []) -> [AvailabilityGrid.Row] {
        AvailabilityGrid.rows(day: day, options: options, offered: offered, zone: zone)
    }

    static func availability(_ slots: [CalendarAvailability.Slot]) -> CalendarAvailability {
        CalendarAvailability(slots: slots, asOf: time(8), ignoresConflicts: true, options: options)
    }

    static var calendar: Calendar { CalendarDateMentions.calendar(zone) }

    // MARK: Which row a finger is on

    @Test func aPositionFindsItsRowAndAGapOrAnEdgeFindsTheNearestOne() {
        let frames = [CGRect(x: 0, y: 0, width: 300, height: 44), CGRect(x: 0, y: 46, width: 300, height: 44),
                      CGRect(x: 0, y: 92, width: 300, height: 44)]
        #expect(AvailabilityGrid.rowIndex(at: 10, frames: frames) == 0)
        #expect(AvailabilityGrid.rowIndex(at: 46, frames: frames) == 1)
        #expect(AvailabilityGrid.rowIndex(at: 60, frames: frames) == 1)
        #expect(AvailabilityGrid.rowIndex(at: 91.5, frames: frames) == 2, "nearer the next row; the exact middle of a gap goes to the earlier one")
        #expect(AvailabilityGrid.rowIndex(at: -40, frames: frames) == 0, "above the first row")
        #expect(AvailabilityGrid.rowIndex(at: 900, frames: frames) == 2, "below the last row")
        #expect(AvailabilityGrid.rowIndex(at: 10, frames: []) == nil)
    }

    @Test func rowsOfAnyHeightWork() {
        let tall = [CGRect(x: 0, y: 0, width: 300, height: 80), CGRect(x: 0, y: 82, width: 300, height: 120)]
        #expect(AvailabilityGrid.rowIndex(at: 100, frames: tall) == 1)
    }

    // MARK: The stretch a drag covers

    @Test func draggingDownCoversBothRowsAndEverythingBetween() throws {
        let rows = Self.rows()
        let span = try #require(AvailabilityGrid.dragSpan(anchor: 1, current: 3, rows: rows, step: Self.step))
        var shown = Self.availability([])
        shown.slots = shown.dragging(from: span.from, to: span.to, calendar: Self.calendar)
        #expect(shown.offered == [CalendarAvailability.Slot(start: Self.time(9, 30), end: Self.time(11))])
    }

    @Test func draggingUpCoversTheSameRowsAsDraggingDown() throws {
        let rows = Self.rows()
        let down = try #require(AvailabilityGrid.dragSpan(anchor: 1, current: 3, rows: rows, step: Self.step))
        let up = try #require(AvailabilityGrid.dragSpan(anchor: 3, current: 1, rows: rows, step: Self.step))
        var first = Self.availability([])
        var second = Self.availability([])
        first.slots = first.dragging(from: down.from, to: down.to, calendar: Self.calendar)
        second.slots = second.dragging(from: up.from, to: up.to, calendar: Self.calendar)
        #expect(first.offered == second.offered && second.offered.count == 1)
    }

    @Test func aDragOnOneRowOffersThatRowAlone() throws {
        let rows = Self.rows()
        let span = try #require(AvailabilityGrid.dragSpan(anchor: 2, current: 2, rows: rows, step: Self.step))
        var shown = Self.availability([])
        shown.slots = shown.dragging(from: span.from, to: span.to, calendar: Self.calendar)
        #expect(shown.offered == [CalendarAvailability.Slot(start: Self.time(10), end: Self.time(10, 30))])
    }

    @Test func aDragThatStartsOnAnOfferedTimeTakesTheStretchOut() throws {
        let offered = [CalendarAvailability.Slot(start: Self.time(9), end: Self.time(11))]
        let rows = Self.rows(offered: offered)
        let leading = rows.prefix(4).map { $0.isOffered }
        #expect(!leading.contains(false))
        let span = try #require(AvailabilityGrid.dragSpan(anchor: 1, current: 2, rows: rows, step: Self.step))
        var shown = Self.availability(offered)
        shown.slots = shown.dragging(from: span.from, to: span.to, calendar: Self.calendar)
        let covered = { (date: Date) in shown.offered.contains { $0.contains(date) } }
        #expect(covered(Self.time(9)) && !covered(Self.time(9, 30)) && !covered(Self.time(10)) && covered(Self.time(10, 30)))
        // Upward from an offered row takes out the same stretch
        var upward = Self.availability(offered)
        let up = try #require(AvailabilityGrid.dragSpan(anchor: 2, current: 1, rows: rows, step: Self.step))
        upward.slots = upward.dragging(from: up.from, to: up.to, calendar: Self.calendar)
        #expect(upward.offered == shown.offered)
    }

    @Test func aRowOutsideTheGridGivesNoSpan() {
        let rows = Self.rows()
        #expect(AvailabilityGrid.dragSpan(anchor: 0, current: 99, rows: rows, step: Self.step) == nil)
        #expect(AvailabilityGrid.dragSpan(anchor: -1, current: 0, rows: rows, step: Self.step) == nil)
    }
}
