import Foundation
import MailFeatures
import MailModel
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EventDetailAndCardsTests {
    static let zone = TimeZone(identifier: "America/Los_Angeles")!

    static func date(_ day: Int, hour: Int, minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    // MARK: Detail

    @Test func aWebAddressOpensAsItIsAndOtherPlacesSearchMaps() throws {
        #expect(EventDetailActions.placeURL("https://example.com/room")?.absoluteString == "https://example.com/room")
        let search = try #require(EventDetailActions.placeURL("1 Main St, Springfield"))
        #expect(search.host() == "maps.apple.com")
        #expect(URLComponents(url: search, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "1 Main St, Springfield")
        #expect(EventDetailActions.placeURL("   ") == nil)
        #expect(EventDetailActions.placeURL("ftp://x")?.host() == "maps.apple.com")
    }

    @Test func joinLinkShowsWithoutItsScheme() throws {
        let url = try #require(URL(string: "https://meet.google.com/abc-defg-hij"))
        #expect(EventDetailActions.shortLink(url) == "meet.google.com/abc-defg-hij")
    }

    // MARK: Invite card

    @Test func foldsOnlyLongNotes() {
        #expect(!InviteCardPresentation.foldsNotes("Short note"))
        #expect(InviteCardPresentation.foldsNotes(String(repeating: "a", count: 241)))
        #expect(InviteCardPresentation.foldsNotes("a\nb\nc\nd"))
    }

    @Test func seriesAnswersCoverYesMaybeNoInThePhoneOrder() {
        #expect(InviteCardPresentation.seriesAnswers == [.accepted, .tentative, .declined])
        #expect(InviteCardPresentation.seriesTitle(.accepted) == "Yes to all events")
        #expect(InviteCardPresentation.seriesTitle(.declined) == "No to all events")
    }

    @Test func answerSpeechNamesTheChoice() {
        #expect(RSVPButtons.spoken(.accepted) == "Yes, I'll attend")
        #expect(RSVPButtons.spoken(.declined) == "No, I won't attend")
        #expect(RSVPButtons.spoken(.tentative) == "Maybe")
    }

    // MARK: Slot card

    @Test func shortTitlesCutAtTwentyFourCharacters() {
        #expect(SlotCardPresentation.short("Weekly sync") == "Weekly sync")
        let long = SlotCardPresentation.short("An extremely long meeting title here")
        #expect(long.hasSuffix("…"))
        #expect(long.count == 24)
    }

    // MARK: Availability grid

    @Test func gridCoversWorkingHoursInHalfHourRowsAndMarksOfferedOnes() {
        let day = Self.date(16, hour: 0)
        let options = CalendarAvailability.Options(minutes: 30, days: 5, startHour: 9, endHour: 12, ranges: false)
        let offered = [CalendarAvailability.Slot(start: Self.date(16, hour: 10), end: Self.date(16, hour: 11))]
        let rows = AvailabilityGrid.rows(day: day, options: options, offered: offered, zone: Self.zone)
        #expect(rows.count == 6)
        #expect(rows.first?.start == Self.date(16, hour: 9))
        #expect(rows.filter(\.isOffered).map(\.start) == [Self.date(16, hour: 10), Self.date(16, hour: 10, minute: 30)])
    }

    @Test func gridUsesQuarterHoursForAFifteenMinuteMeeting() {
        let options = CalendarAvailability.Options(minutes: 15, days: 5, startHour: 9, endHour: 10, ranges: false)
        let rows = AvailabilityGrid.rows(day: Self.date(16, hour: 0), options: options, offered: [], zone: Self.zone)
        #expect(rows.count == 4)
    }

    @Test func hourChoicesKeepTheCurrentValue() {
        #expect(AvailabilityGrid.choices(AvailabilityGrid.startChoices, including: 7) == AvailabilityGrid.startChoices)
        #expect(AvailabilityGrid.choices(AvailabilityGrid.startChoices, including: 3).first == 3)
    }

    // MARK: Day sheet

    @Test func newEventStartsAtOpeningHourOnAFutureDayAndNextHalfHourToday() {
        let day = Self.date(16, hour: 0)
        let earlier = Self.date(15, hour: 12)
        #expect(DayContextRows.newEventStart(on: day, now: earlier, zone: Self.zone) == Self.date(16, hour: 9))
        let now = Self.date(16, hour: 13, minute: 10)
        #expect(DayContextRows.newEventStart(on: day, now: now, zone: Self.zone) == Self.date(16, hour: 13, minute: 30))
        let before = Self.date(16, hour: 7)
        #expect(DayContextRows.newEventStart(on: day, now: before, zone: Self.zone) == Self.date(16, hour: 9))
    }

    // MARK: Settings text

    @Test func settingsWordingNeverMentionsAMac() {
        let texts = [CalendarSettingsPhoneText.zoneNote, CalendarSettingsPhoneText.meetNote,
                     CalendarSettingsPhoneText.schedulingNote, CalendarSettingsPhoneText.linkNote,
                     CalendarSettingsPhoneText.showAllNote]
        #expect(texts.allSatisfy { !$0.contains("Mac") })
    }

    @Test func schedulingLinkTrimsAndEmptyClears() {
        #expect(CalendarSettingsPhoneText.link(from: "  https://cal.example/me ") == "https://cal.example/me")
        #expect(CalendarSettingsPhoneText.link(from: "   ") == nil)
    }

    @Test func bufferTitlesNameNone() {
        #expect(CalendarSettingsPhoneText.bufferTitle(0) == "None")
        #expect(CalendarSettingsPhoneText.bufferTitle(15) == "15 min")
    }
}
