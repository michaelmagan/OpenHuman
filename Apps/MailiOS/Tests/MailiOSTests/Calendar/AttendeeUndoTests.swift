import Foundation
import MailFakes
import MailFeatures
import MailModel
import OpenHumanCore
import Testing
@testable import OpenHumanMail

/// Saving an event that has guests holds the change for a few seconds before Google emails them; Undo inside that
/// window sends nothing, and Undo after it can't take the emails back.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct AttendeeUndoTests {
    typealias Fixture = PhoneCalendarFixture

    private func edited(guests: [EmailAddress]) async throws -> Fixture {
        let f = Fixture(events: [Fixture.single(guests: guests)])
        try await f.open("one")
        let card = try #require(f.model.card)
        #expect(EventDetailActions.editsInPlace(card), "this calendar edits in place")
        f.model.card?.title = "Renamed"
        return f
    }

    @Test func guestsAreEmailedOnlyAfterTheUndoWindow() async throws {
        let f = try await edited(guests: [Fixture.guest])
        await f.model.saveCard()
        #expect(f.model.heldWriteCountForTesting == 1 && f.model.card == nil)
        #expect(f.writes.isEmpty, "nothing is sent while the window is open")
        await f.finishHeld()
        #expect(f.updates.count == 1)
        #expect(f.updates.first?.id == "one" && f.updates.first?.changes.title == "Renamed")
        #expect(f.updates.first?.sendUpdates == .all, "Google tells the guests")
        #expect(f.model.heldWriteCountForTesting == 0)
    }

    @Test func undoInsideTheWindowSendsNothingAndTellsNoOne() async throws {
        let f = try await edited(guests: [Fixture.guest])
        await f.model.saveCard()
        await f.env.undo?.undoLast()
        await f.finishHeld()
        #expect(f.writes.isEmpty, "no update, move or email")
        #expect(f.calendar.allEvents.first?.title == "Planning")
        #expect(f.model.heldWriteCountForTesting == 0)
    }

    @Test func undoAfterTheWindowCannotTakeTheEmailsBack() async throws {
        let f = try await edited(guests: [Fixture.guest])
        await f.model.saveCard()
        await f.finishHeld()
        let sent = f.writes.count
        await f.env.undo?.undoLast()
        #expect(f.writes.count == sent && sent == 1, "Undo sends no second change")
        #expect(f.calendar.allEvents.first?.title == "Renamed")
    }

    @Test func aMoveWithGuestsIsHeldToo() async throws {
        let f = Fixture(events: [Fixture.single(guests: [Fixture.guest])])
        try await f.open("one")
        let card = try #require(f.model.card)
        let moved = EventDetailActions.moved(card, start: card.start.addingTimeInterval(3_600))
        f.model.card = moved
        await f.model.saveCard()
        #expect(f.model.heldWriteCountForTesting == 1 && f.writes.isEmpty)
        await f.env.undo?.undoLast()
        await f.finishHeld()
        #expect(f.writes.isEmpty, "an undone move is never sent")

        let again = Fixture(events: [Fixture.single(guests: [Fixture.guest])])
        try await again.open("one")
        again.model.card = EventDetailActions.moved(try #require(again.model.card), start: card.start.addingTimeInterval(3_600))
        await again.model.saveCard()
        await again.finishHeld()
        #expect(again.moves.count == 1 && again.moves.first?.sendUpdates == .all)
        #expect(again.moves.first?.start == card.start.addingTimeInterval(3_600))
        #expect(again.moves.first?.end == card.end.addingTimeInterval(3_600), "the length is kept")
    }

    @Test func anEventWithoutGuestsSavesAtOnceWithoutTellingAnyone() async throws {
        let f = try await edited(guests: [])
        await f.model.saveCard()
        #expect(f.model.heldWriteCountForTesting == 0, "no one to email, so no window")
        #expect(f.updates.count == 1 && f.updates.first?.sendUpdates == CalendarSendUpdates.none)
    }

    @Test func aFormSaveWithGuestsIsHeldAndUndoneTheSameWay() async throws {
        let f = Fixture(events: [Fixture.single(guests: [Fixture.guest])], abilities: Fixture.fullEdit)
        let session = EventEditorSession(window: f.model, origin: .existing(eventID: "one", calendarKey: Fixture.owner,
                                                                          around: Fixture.date(11, 1)))
        await session.start()
        #expect(session.phase == .ready)
        f.model.card?.form?.title = "Renamed"
        await session.save()
        #expect(f.model.heldWriteCountForTesting == 1 && f.writes.isEmpty, "guests aren't told yet")
        await f.env.undo?.undoLast()
        await f.finishHeld()
        #expect(f.writes.isEmpty, "an undone edit is never sent")
    }
}

/// The in-place editor a card gets when its calendar has no full form.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct InPlaceEditTests {
    typealias Fixture = PhoneCalendarFixture

    @Test func aCardWithoutAFullFormIsEditedInPlaceAndOneWithAFormOrNoRightsIsNot() async throws {
        let mine = Fixture(events: [Fixture.single(guests: [])])
        try await mine.open("one")
        #expect(EventDetailActions.editsInPlace(try #require(mine.model.card)))
        #expect(mine.model.card?.hasChanges == false)

        let full = Fixture(events: [Fixture.single(guests: [])], abilities: Fixture.fullEdit)
        try await full.open("one")
        #expect(!EventDetailActions.editsInPlace(try #require(full.model.card)), "the editor sheet handles a full form")

        let theirs = Fixture(events: [Fixture.single(guests: [Fixture.guest, FakeCorpus.me], organizer: false)],
                             abilities: Fixture.invited)
        try await theirs.open("one")
        #expect(!EventDetailActions.editsInPlace(try #require(theirs.model.card)), "someone else's event stays read-only")
    }

    @Test func editsTurnIntoChangesAndCancelDropsThem() async throws {
        let f = Fixture(events: [Fixture.single(guests: [])])
        try await f.open("one")
        f.model.card?.title = "Renamed"
        f.model.card?.location = "Room 2"
        #expect(f.model.card?.hasChanges == true)
        #expect(f.model.card?.changes.title == "Renamed" && f.model.card?.changes.location == "Room 2")
        f.model.closeCard()
        #expect(f.model.card == nil && f.writes.isEmpty && f.calendar.allEvents.first?.title == "Planning")

        try await f.open("one")
        f.model.card?.notes = "Agenda"
        await f.model.saveCard()
        await f.finishHeld()
        #expect(f.updates.first?.changes.notes == "Agenda" && f.updates.first?.changes.title == nil)
    }

    @Test func savingWithoutChangesJustClosesTheCard() async throws {
        let f = Fixture(events: [Fixture.single(guests: [])])
        try await f.open("one")
        await f.model.saveCard()
        #expect(f.model.card == nil && f.writes.isEmpty)
    }

    @Test func movingTheStartKeepsTheLengthAndNeverShrinksBelowFifteenMinutes() async throws {
        let f = Fixture(events: [Fixture.single(guests: [])])
        try await f.open("one")
        let card = try #require(f.model.card)
        let later = EventDetailActions.moved(card, start: card.start.addingTimeInterval(7_200))
        #expect(later.end.timeIntervalSince(later.start) == 3_600)
        var empty = card
        empty.end = empty.start
        let grown = EventDetailActions.moved(empty, start: card.start)
        #expect(grown.end.timeIntervalSince(grown.start) == 15 * 60)
        #expect(later.timesChanged && later.hasChanges)
    }
}
