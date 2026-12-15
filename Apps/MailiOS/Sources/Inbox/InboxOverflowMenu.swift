import MailActions
import MailFeatures
import SwiftUI

/// The inbox's "more" menu: select mode, undo and redo, a split from the open search, the swipe actions.
struct InboxOverflowMenu: View {
    let phone: PhoneMail

    var body: some View {
        Section {
            Button("Select", systemImage: "checkmark.circle") { phone.beginSelecting() }
                .disabled(phone.shownRows.isEmpty)
            if phone.isSearching, phone.environment.actions.availability(.splitFromSearch, host: phone.router).isEnabled {
                Button("Make a split from this search", systemImage: "rectangle.split.3x1") {
                    phone.environment.actions.perform(.splitFromSearch, source: .menu, host: phone.router)
                }
            }
        }
        Section {
            Button(phone.undoTitle.map { "Undo \($0)" } ?? "Undo", systemImage: "arrow.uturn.backward") { phone.undo() }
                .disabled(!phone.canUndo)
            Button(phone.redoTitle.map { "Redo \($0)" } ?? "Redo", systemImage: "arrow.uturn.forward") { phone.redo() }
                .disabled(!phone.canRedo)
        }
        Menu("Swipe actions", systemImage: "hand.draw") {
            SwipeActionPickers()
        }
    }
}
