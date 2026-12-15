import MailFeatures
import MailModel
import SwiftUI

/// Where a message shows its calendar cards: the invite card (RSVP) and the suggested-times card. The calendar
/// feature fills this view; until then it draws nothing.
struct ReaderCalendarCards: View {
    let phone: PhoneMail
    let reader: ReaderModel
    let message: ReaderModel.Message

    var body: some View { EmptyView() }
}
