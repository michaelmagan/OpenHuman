import Foundation
import MailFeatures
import MailModel
import SwiftUI

/// The ways the reader and the composer reach the calendar: one call each, so they add no calendar logic of their own.
@MainActor
enum CalendarEntryPoints {
    /// "Add to calendar" on a conversation: the editor opens with the conversation's title, guests and time.
    static func addToCalendar(thread: ThreadKey, phone: PhoneMail) {
        phone.present(.eventEditor(PhoneEventEditorRoute(thread: thread)))
    }

    /// A date in a message: the sheet for that day.
    static func showDay(_ day: Date, phone: PhoneMail) {
        phone.present(.dayContext(day))
    }

    /// A date and time in a message: its day opens and the event begins there, from the conversation.
    static func createEvent(at mention: CalendarDateMention, thread: ThreadKey, phone: PhoneMail) async {
        guard let sidebar = phone.environment.calendarSidebar else { return }
        await sidebar.beginDraft(for: thread, at: mention)
        guard sidebar.draft != nil else { return }
        phone.present(.eventEditor(PhoneEventEditorRoute(thread: thread, adoptsDraft: true)))
    }

    /// The scheduling card of a conversation that proposes a time.
    static func showSlots(thread: ThreadKey, phone: PhoneMail) {
        phone.present(.slots(thread))
    }

    /// The times sheet of an open draft.
    static func showAvailability(session: ComposeSession, phone: PhoneMail) {
        phone.present(.availability(session.id))
    }
}

/// What a message shows from the calendar: the invitation card when it carries one, and the scheduling card on the
/// newest message of a conversation that proposes a time.
struct MessageCalendarCards: View {
    let phone: PhoneMail
    let thread: ThreadKey
    let message: MessageSummary
    let isNewest: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if InviteCenter.mayHaveCard(message) {
                InviteCardHost(phone: phone, message: message.id)
                    .task(id: message.id) { phone.environment.invites.load(message, in: thread) }
            }
            if isNewest {
                SlotCardHost(phone: phone, thread: thread)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
