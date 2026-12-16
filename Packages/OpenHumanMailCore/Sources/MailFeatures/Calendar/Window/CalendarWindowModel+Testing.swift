import Foundation
import MailModel

// Seams for tests in other modules. They only expose what the module's own tests already reach; nothing here changes
// how the window behaves.
extension CalendarWindowModel {
    /// Replaces the wait that ends a hold, so a test decides when the held write goes out.
    public func setHoldWaitForTesting(_ wait: @escaping @Sendable (Duration) async throws -> Void) {
        sleep = wait
    }

    /// How many writes are waiting inside their undo window.
    public var heldWriteCountForTesting: Int { held.count }

    /// Waits for every write that is inside its hold to finish. Release the wait given to `setHoldWaitForTesting` first.
    public func finishHeldWritesForTesting() async {
        let tasks = Array(held.values)
        for task in tasks { await task.value }
    }
}

extension CalendarRemoveQuestion {
    /// A removal question without opening a card, for checking what a dialog offers.
    public static func forTesting(eventID: String = "event", title: String = "Planning", emailsPeople: Bool = false,
                                  isRecurring: Bool = false, isInvite: Bool = false, canRecreate: Bool = false,
                                  availableScopes: [CalendarRecurrenceScope]? = nil,
                                  note: String? = nil) -> CalendarRemoveQuestion {
        var question = CalendarRemoveQuestion(eventID: eventID, title: title, emailsPeople: emailsPeople)
        question.isRecurring = isRecurring
        question.isInvite = isInvite
        question.canRecreate = canRecreate
        question.availableScopes = availableScopes ?? (isRecurring ? CalendarRecurrenceScope.removalOptions : [.thisEvent])
        question.note = note
        return question
    }
}
