import Foundation
import MailFakes
import MailFeatures
import MailModel
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RecurrenceScopeDialogTests {
    typealias Fixture = PhoneCalendarFixture

    // MARK: What the dialog offers

    @Test func aRepeatingEventListsAllThreeChoicesInTheMacOrder() {
        let question = CalendarRemoveQuestion.forTesting(isRecurring: true)
        let choices = RemovalDialogContent.buttons(for: question)
        #expect(choices.map(\.scope) == [.thisEvent, .allEvents, .thisAndFollowing])
        #expect(choices.map(\.title) == ["This event", "All events in the series", "This and future events"])
        #expect(choices.map(\.isEnabled) == [true, true, true])
    }

    @Test func aChoiceTheCalendarCannotDoStaysListedButOffAndIsNeverSwappedForAnother() {
        let question = CalendarRemoveQuestion.forTesting(isRecurring: true, availableScopes: [.thisEvent, .allEvents])
        let choices = RemovalDialogContent.buttons(for: question)
        #expect(choices.count == 3)
        #expect(choices.first { $0.scope == .thisAndFollowing }?.isEnabled == false)
        #expect(choices.filter(\.isEnabled).map(\.scope) == [.thisEvent, .allEvents])
        let none = CalendarRemoveQuestion.forTesting(isRecurring: true, availableScopes: [])
        #expect(RemovalDialogContent.buttons(for: none).count == 3)
        #expect(RemovalDialogContent.buttons(for: none).allSatisfy { !$0.isEnabled })
    }

    @Test func aSingleEventHasOneConfirmAndAnInvitationSaysRemove() {
        let single = CalendarRemoveQuestion.forTesting()
        #expect(RemovalDialogContent.buttons(for: single) == [.init(scope: .thisEvent, title: "Delete", isEnabled: true)])
        #expect(RemovalDialogContent.title(for: single) == "Delete event")
        let invite = CalendarRemoveQuestion.forTesting(isInvite: true)
        #expect(RemovalDialogContent.buttons(for: invite) == [.init(scope: .thisEvent, title: "Remove", isEnabled: true)])
        #expect(RemovalDialogContent.title(for: invite) == "Remove event")
    }

    @Test func aNoteFollowsTheQuestionAfterABlankLine() {
        let plain = CalendarRemoveQuestion.forTesting(isRecurring: true)
        #expect(RemovalDialogContent.message(for: plain) == plain.text)
        let noted = CalendarRemoveQuestion.forTesting(isRecurring: true, note: "Only the organizer can end this series early.")
        #expect(RemovalDialogContent.message(for: noted) == noted.text + "\n\nOnly the organizer can end this series early.")
        let empty = CalendarRemoveQuestion.forTesting(isRecurring: true, note: "")
        #expect(RemovalDialogContent.message(for: empty) == empty.text)
    }

    // MARK: Deleting

    @Test func eachDeleteScopeReachesTheCalendarOnceAfterTheHoldAndRemovesOnlyItsEvents() async throws {
        let survivors: [(CalendarRecurrenceScope, [String])] = [(.thisEvent, ["first", "last"]), (.allEvents, []),
                                                                (.thisAndFollowing, ["first"])]
        for (scope, left) in survivors {
            let f = Fixture(events: Fixture.series(organizer: true))
            try await f.open("middle")
            f.model.askToRemoveCardEvent()
            let question = try #require(f.model.removeQuestion)
            #expect(question.isRecurring && question.availableScopes == CalendarRecurrenceScope.removalOptions)
            await f.model.confirmRemove(scope, questionID: question.id)
            #expect(f.model.removeQuestion == nil && f.model.heldWriteCountForTesting == 1)
            #expect(f.writes.isEmpty, "nothing leaves during the hold")
            await f.finishHeld()
            #expect(f.scopedRemovals == [ScopedRemoval(id: "middle", scope: scope)])
            #expect(f.calendar.allEvents.map(\.id).sorted() == left.sorted())
            #expect(f.calendar.created.isEmpty)
        }
    }

    @Test func aStaleOrRepeatedAnswerDoesNothing() async throws {
        let f = Fixture(events: Fixture.series(organizer: true))
        try await f.open("middle")
        f.model.askToRemoveCardEvent()
        let question = try #require(f.model.removeQuestion)
        await f.model.confirmRemove(.allEvents, questionID: UUID())
        #expect(f.model.removeQuestion?.id == question.id && f.model.heldWriteCountForTesting == 0, "another question's id")
        await f.model.confirmRemove(.thisEvent, questionID: question.id)
        await f.model.confirmRemove(.allEvents, questionID: question.id)
        #expect(f.model.heldWriteCountForTesting == 1, "the second tap on the same question is ignored")
        await f.finishHeld()
        #expect(f.scopedRemovals == [ScopedRemoval(id: "middle", scope: .thisEvent)])
    }

    @Test func cancelAsksNothingOfTheCalendarAndKeepsTheCard() async throws {
        let f = Fixture(events: Fixture.series(organizer: true))
        try await f.open("middle")
        f.model.askToRemoveCardEvent()
        await f.model.escape()
        #expect(f.model.removeQuestion == nil && f.model.card != nil && f.model.heldWriteCountForTesting == 0)
        #expect(f.writes.isEmpty && f.calendar.allEvents.count == 3)
    }

    @Test func undoInsideTheHoldKeepsEveryEventForEachScope() async throws {
        for scope in CalendarRecurrenceScope.removalOptions {
            let f = Fixture(events: Fixture.series(organizer: true))
            try await f.open("middle")
            let inView = f.model.shownEvents.count
            #expect(inView >= 1, "the visible range holds at least the opened event")
            f.model.askToRemoveCardEvent()
            await f.model.confirmRemove(scope, questionID: try #require(f.model.removeQuestion).id)
            #expect(f.model.shownEvents.count < inView, "the removed events leave the view during the hold")
            await f.env.undo?.undoLast()
            await f.finishHeld()
            #expect(f.writes.isEmpty && f.calendar.allEvents.count == 3)
            #expect(f.model.heldWriteCountForTesting == 0 && f.model.shownEvents.count == inView, "the events are back")
        }
    }

    @Test func aScopeTheCalendarCannotDoIsRefusedWithoutHoldingOrSwappingAScope() async throws {
        let f = Fixture(events: Fixture.series(organizer: true), removalScopes: [.thisEvent, .allEvents])
        try await f.open("middle")
        f.model.askToRemoveCardEvent()
        let question = try #require(f.model.removeQuestion)
        #expect(question.availableScopes == [.thisEvent, .allEvents])
        #expect(question.note == "This calendar can't remove some repeating-event scopes from Mail.")
        await f.model.confirmRemove(.thisAndFollowing, questionID: question.id)
        #expect(f.model.removeQuestion?.id == question.id, "the question stays open")
        #expect(f.model.removeQuestion?.note?.contains("doesn't support that deletion scope") == true)
        #expect(f.model.heldWriteCountForTesting == 0 && f.writes.isEmpty)
    }

    @Test func aGuestCanLeaveOneOrAllButOnlyTheOrganizerCanEndASeriesEarly() async throws {
        let f = Fixture(events: Fixture.series(organizer: false), abilities: Fixture.invited)
        try await f.open("middle")
        f.model.askToRemoveCardEvent()
        let question = try #require(f.model.removeQuestion)
        #expect(question.isInvite && question.isRecurring)
        #expect(question.availableScopes == [.thisEvent, .allEvents])
        #expect(question.note == CalendarRemoveQuestion.organizerOnlyFuture)
        let choices = RemovalDialogContent.buttons(for: question)
        #expect(choices.map(\.scope) == [.thisEvent, .allEvents, .thisAndFollowing])
        #expect(choices.map(\.isEnabled) == [true, true, false])
        #expect(RemovalDialogContent.title(for: question) == "Remove event")
        await f.model.confirmRemove(.thisAndFollowing, questionID: question.id)
        #expect(f.model.heldWriteCountForTesting == 0 && f.model.removeQuestion != nil, "the future scope can't be chosen")
        await f.model.confirmRemove(.allEvents, questionID: question.id)
        await f.finishHeld()
        #expect(f.scopedRemovals == [ScopedRemoval(id: "middle", scope: .allEvents)])
        #expect(!f.calendar.calls.contains { if case .respond = $0 { true } else { false } }, "removing never answers")
    }

    @Test func aRepeatingEventIsNeverBroughtBackByUndoAfterTheHold() async throws {
        let f = Fixture(events: Fixture.series(organizer: true, guests: []))
        try await f.open("middle")
        f.model.askToRemoveCardEvent()
        let question = try #require(f.model.removeQuestion)
        #expect(!question.canRecreate, "a series can't be recreated as one new event")
        #expect(!question.text.contains("brings it back"))
        await f.model.confirmRemove(.allEvents, questionID: question.id)
        await f.finishHeld()
        await f.env.undo?.undoLast()
        #expect(f.calendar.created.isEmpty && f.calendar.allEvents.isEmpty)
        #expect(f.scopedRemovals == [ScopedRemoval(id: "middle", scope: .allEvents)], "one removal and no second try")
    }

    @Test func aRepeatingQuestionSaysGoogleNotifiesGuestsAndUndoIsShort() {
        let repeating = CalendarRemoveQuestion.forTesting(isRecurring: true)
        #expect(repeating.text.contains("Google will notify guests"))
        #expect(repeating.text.contains("undo for a few seconds"))
    }

    // MARK: Editing

    @Test func eachEditScopeReachesTheCalendarWithItsOwnScope() async throws {
        for scope in CalendarRecurrenceScope.allCases {
            let f = Fixture(events: Fixture.series(organizer: true, guests: []), abilities: Fixture.fullEdit)
            let session = EventEditorSession(window: f.model, origin: .existing(eventID: "middle", calendarKey: Fixture.owner,
                                                                              around: Fixture.date(11, 1)))
            await session.start()
            #expect(session.phase == .ready)
            f.model.card?.form?.title = "Weekly planning"
            await session.save()
            let question = try #require(session.scopeQuestion)
            #expect(question.scopes.contains(.thisEvent) && question.scopes.contains(.allEvents))
            #expect(f.patches.isEmpty, "nothing is saved before the answer")
            await session.answer(scope)
            await f.finishHeld()
            let sent = try #require(f.patches.first)
            #expect(f.patches.count == 1 && sent.id == "middle" && sent.scope == scope && sent.patch.title == "Weekly planning")
            #expect(session.scopeQuestion == nil)
        }
    }

    @Test func cancelOnTheEditQuestionKeepsTheTypedTextAndSavesNothing() async throws {
        let f = Fixture(events: Fixture.series(organizer: true, guests: []), abilities: Fixture.fullEdit)
        let session = EventEditorSession(window: f.model, origin: .existing(eventID: "middle", calendarKey: Fixture.owner,
                                                                          around: Fixture.date(11, 1)))
        await session.start()
        f.model.card?.form?.title = "Weekly planning"
        await session.save()
        #expect(session.scopeQuestion != nil)
        await session.dismissScopeQuestion()
        #expect(session.scopeQuestion == nil && f.model.card?.form?.title == "Weekly planning")
        #expect(f.patches.isEmpty && f.writes.isEmpty)
    }

    @Test func aCalendarWithoutTheFullEditorAnswersOnlyThisEventForARepeatingSave() async throws {
        let f = Fixture(events: Fixture.series(organizer: true, guests: []))
        try await f.open("middle")
        let card = try #require(f.model.card)
        #expect(EventDetailActions.editsInPlace(card))
        f.model.card?.title = "Weekly planning"
        await f.model.saveCard()
        let question = try #require(f.model.scopeQuestion)
        #expect(question.action == .save && f.writes.isEmpty)
        await f.model.answerScope(.allEvents)
        #expect(f.writes.isEmpty && f.model.card?.note?.contains("one event of a series at a time") == true)
        await f.model.saveCard()
        await f.model.answerScope(.thisEvent)
        await f.finishHeld()
        #expect(f.updates.first?.id == "middle" && f.updates.first?.changes.title == "Weekly planning")
    }
}
