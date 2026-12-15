import MailFeatures
import MailModel
import SwiftUI

/// Where a message shows its calendar cards: the invite card (RSVP) and the suggested-times card.
struct ReaderCalendarCards: View {
    let phone: PhoneMail
    let reader: ReaderModel
    let message: ReaderModel.Message

    var body: some View {
        MessageCalendarCards(phone: phone, thread: reader.thread, message: message.summary,
                             isNewest: message.id == reader.messages.last?.id)
    }
}
