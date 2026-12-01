import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

private let utc = TimeZone(identifier: "UTC")!
private let utcCalendar = CalendarDateMentions.calendar(utc)
private let owner = "robin@example.com"
private let sam = EmailAddress(name: "Sam Rivera", email: "sam@example.org")
private let fullEdit: CalendarAbilities = [.respond, .editDetails, .remove, .editFull]

private func at(_ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
    utcCalendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute))!
}

private func own(_ id: String, _ start: Date, series: String? = nil) -> CalendarEvent {
    CalendarEvent(id: id, title: "Planning", start: start, end: start.addingTimeInterval(3_600), organizerIsMe: true,
                  location: "Room 1", notes: "Agenda", recurringEventID: series)
}

private func patches(_ calendar: FakeCalendar) -> [(id: String, patch: CalendarEventPatch, scope: CalendarRecurrenceScope)] {
    calendar.calls.compactMap { call in
        if case .patch(let id, let patch, let scope, _) = call { return (id, patch, scope) }
        return nil
    }
}

@MainActor
private struct EditSetup {
    let env: AppEnvironment
    let model: CalendarWindowModel
    let calendar: FakeCalendar

    init(_ events: [CalendarEvent], abilities: CalendarAbilities = fullEdit) {
        calendar = FakeCalendar(events: events, info: CalendarProviderInfo(name: "Google Calendar", account: owner),
                                abilities: abilities)
        let connections = FakeCalendarConnections(providers: [owner: calendar], windowAccount: owner)
        env = AppEnvironment.fake(corpus: FakeCorpus.rich(threadCount: 4, now: fixedNow),
                                  options: .init(remoteAck: .immediate), featureFlags: FeatureFlags(),
                                  calendar: calendar, calendarConnections: connections)
        let sidebar = env.calendarSidebar!
        sidebar.timeZone = utc
        sidebar.now = { at(12, 9) }
        model = env.calendarWindow!
        model.timeZone = utc
        model.firstWeekday = 1
        model.now = { at(12, 9) }
        model.confirmsMovesOverride = false
    }
}

@MainActor
@Suite struct CalendarSidebarEditTests {
    @Test func editingInTheSidebarOpensTheEventsValuesWithoutOpeningTheCalendar() async throws {
        let event = own("one", at(13, 9))
        let setup = EditSetup([event])
        let model = setup.model
        #expect(await model.editInSidebar(event, calendarKey: owner))
        let card = try #require(model.sidebarCard)
        let form = try #require(card.form)
        #expect(!model.isOpen, "the calendar stays closed")
        #expect(form.title == "Planning" && form.location == "Room 1" && form.notes == "Agenda")
        #expect(form.start == at(13, 9) && form.end == at(13, 10) && !form.isAllDay)
        #expect(card.calendarKey == owner && !card.hasChanges)
        #expect(patches(setup.calendar).isEmpty)
    }

    @Test func saveSendsTheEditedFieldsThroughTheCalendarsSave() async throws {
        let event = own("one", at(13, 9))
        let setup = EditSetup([event])
        let model = setup.model
        #expect(await model.editInSidebar(event, calendarKey: owner))
        model.card?.form?.title = "Planning review"
        model.card?.form?.location = "Room 2"
        model.card?.form?.setStart(at(13, 11))
        #expect(model.sidebarCard?.hasChanges == true)
        await model.saveCard()
        let sent = try #require(patches(setup.calendar).first)
        #expect(patches(setup.calendar).count == 1)
        #expect(sent.id == "one" && sent.scope == .thisEvent)
        #expect(sent.patch.title == "Planning review" && sent.patch.location == "Room 2" && sent.patch.notes == nil)
        #expect(sent.patch.time?.start == at(13, 11) && sent.patch.time?.end == at(13, 12))
        #expect(model.sidebarCard == nil && model.card == nil, "a saved card closes")
        let saved = try #require(setup.calendar.allEvents.first)
        #expect(saved.title == "Planning review" && saved.location == "Room 2" && saved.start == at(13, 11))
        #expect(!model.isOpen)
    }

    @Test func cancelLeavesTheEventAsItWas() async throws {
        let event = own("one", at(13, 9))
        let setup = EditSetup([event])
        let model = setup.model
        #expect(await model.editInSidebar(event, calendarKey: owner))
        model.card?.form?.title = "Something else"
        model.card?.form?.setStart(at(13, 15))
        model.cancelSidebarEdit()
        #expect(model.sidebarCard == nil && model.card == nil)
        #expect(patches(setup.calendar).isEmpty)
        let kept = try #require(setup.calendar.allEvents.first)
        #expect(kept.title == "Planning" && kept.start == at(13, 9))
    }

    @Test func escapeClosesTheCardWithoutSaving() async throws {
        let event = own("one", at(13, 9))
        let setup = EditSetup([event])
        let model = setup.model
        #expect(await model.editInSidebar(event, calendarKey: owner))
        model.card?.form?.title = "Something else"
        model.escapeSidebarEdit()
        #expect(model.sidebarCard == nil && patches(setup.calendar).isEmpty)
    }

    @Test func anEventTheUserCannotChangeDoesNotOpenInTheSidebar() async throws {
        let invitation = CalendarEvent(id: "theirs", title: "Vendor review", start: at(13, 14), end: at(13, 15),
                                       attendees: [sam], organizerIsMe: false, myResponse: .needsAction)
        let setup = EditSetup([invitation])
        let model = setup.model
        #expect(!(await model.editInSidebar(invitation, calendarKey: owner)), "someone else organizes it")
        #expect(model.sidebarCard == nil && model.card == nil && !model.isOpen)

        let placeholder = own(CalendarSidebarModel.placeholderPrefix + "pending", at(13, 9))
        #expect(!(await model.editInSidebar(placeholder, calendarKey: owner)), "still being created")
        #expect(model.card == nil)
    }

    @Test func aCalendarWithoutTheFullEditorKeepsTheEventInTheCalendarsEditor() async throws {
        let event = own("one", at(13, 9))
        let setup = EditSetup([event], abilities: [.respond, .editDetails, .remove])
        let model = setup.model
        #expect(!(await model.editInSidebar(event, calendarKey: owner)))
        #expect(model.sidebarCard == nil && model.card == nil)
    }

    @Test func aRepeatingEventAsksWhichEventsToChangeBeforeSaving() async throws {
        let occurrence = own("w_20261013", at(13, 9), series: "w")
        let setup = EditSetup([occurrence])
        let model = setup.model
        #expect(await model.editInSidebar(occurrence, calendarKey: owner))
        model.card?.form?.title = "Weekly planning"
        await model.saveCard()
        let question = try #require(model.sidebarScopeQuestion)
        #expect(question.scopes.contains(.thisEvent) && question.scopes.contains(.allEvents))
        #expect(patches(setup.calendar).isEmpty, "nothing is saved before the answer")
        #expect(model.sidebarCard != nil)

        model.dismissSidebarScopeQuestion()
        #expect(model.sidebarScopeQuestion == nil && model.sidebarCard?.form?.title == "Weekly planning",
                "Cancel on the question keeps the card and what was typed")

        await model.saveCard()
        #expect(model.sidebarScopeQuestion != nil)
        await model.answerRecurrenceScope(.thisEvent)
        let sent = try #require(patches(setup.calendar).first)
        #expect(sent.id == occurrence.id && sent.scope == .thisEvent && sent.patch.title == "Weekly planning")
        #expect(model.sidebarCard == nil && model.sidebarScopeQuestion == nil)
    }

    @Test func openInCalendarCarriesWhatWasTyped() async throws {
        let event = own("one", at(13, 9))
        let setup = EditSetup([event])
        let model = setup.model
        #expect(await model.editInSidebar(event, calendarKey: owner))
        model.card?.form?.title = "Typed here"
        await model.openSidebarEditInCalendar()
        #expect(model.isOpen)
        #expect(model.sidebarCard == nil, "the calendar shows the card now")
        #expect(model.card?.form?.title == "Typed here" && model.card?.event.id == "one")
        #expect(patches(setup.calendar).isEmpty)
    }

    @Test func theCalendarClosingDropsTheCard() async throws {
        let event = own("one", at(13, 9))
        let setup = EditSetup([event])
        let model = setup.model
        #expect(await model.editInSidebar(event, calendarKey: owner))
        await model.open()
        #expect(model.sidebarCard == nil)
        model.stepAside()
        #expect(model.card == nil && model.sidebarCard == nil)
    }
}
