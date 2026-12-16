import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

private let utc = TimeZone(identifier: "UTC")!
private let owner = "robin@example.com"
private let guest = EmailAddress(name: "Sam Rivera", email: "sam@example.org")

private func at(_ day: Int, _ hour: Int = 0) -> Date {
    CalendarDateMentions.calendar(utc).date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!
}

@MainActor
@Suite struct CalendarTestingSeamTests {
    @Test func aQuestionForTestingOffersAllThreeScopesForARepeatingEventAndOneChoiceOtherwise() {
        let repeating = CalendarRemoveQuestion.forTesting(isRecurring: true)
        #expect(repeating.availableScopes == CalendarRecurrenceScope.removalOptions)
        #expect(repeating.text.contains("Choose which events to remove"))
        let single = CalendarRemoveQuestion.forTesting()
        #expect(single.availableScopes == [.thisEvent] && single.confirmTitle == "Delete")
        let invite = CalendarRemoveQuestion.forTesting(isInvite: true, availableScopes: [.thisEvent], note: "Why")
        #expect(invite.confirmTitle == "Remove" && invite.note == "Why")
    }

    @Test func aHeldWriteWaitsForTheWaitGivenToTheSeamAndCancelsOnUndo() async throws {
        let event = CalendarEvent(id: "one", title: "Planning", start: at(13, 9), end: at(13, 10), attendees: [guest],
                                  organizerIsMe: true)
        let calendar = FakeCalendar(events: [event], info: CalendarProviderInfo(name: "Google Calendar", account: owner))
        let connections = FakeCalendarConnections(providers: [owner: calendar], windowAccount: owner)
        let env = AppEnvironment.fake(corpus: FakeCorpus.rich(threadCount: 4, now: fixedNow),
                                      options: .init(remoteAck: .immediate), featureFlags: FeatureFlags(),
                                      calendar: calendar, calendarConnections: connections)
        let model = try #require(env.calendarWindow)
        model.timeZone = utc
        model.now = { at(12, 9) }
        let gate = TestGate()
        model.setHoldWaitForTesting { _ in await gate.wait() }
        await model.open()
        model.openEvent(try #require(model.shownEvents.first))
        model.card?.title = "Renamed"
        await model.saveCard()
        #expect(model.heldWriteCountForTesting == 1)
        #expect(!calendar.calls.contains { if case .update = $0 { true } else { false } }, "guests aren't told yet")
        await env.undo?.undoLast()
        gate.release()
        await model.finishHeldWritesForTesting()
        #expect(model.heldWriteCountForTesting == 0)
        #expect(!calendar.calls.contains { if case .update = $0 { true } else { false } }, "an undone save sends nothing")
    }
}
