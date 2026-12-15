import MailFeatures
import MailModel
import SwiftUI

/// What the removal dialog offers for a question: the labels and which are on. Pure over the question, so the
/// edge cases the Mac fixed are checkable without a view.
enum RemovalDialogContent {
    struct Choice: Equatable {
        let scope: CalendarRecurrenceScope
        let title: String
        let isEnabled: Bool
    }

    /// A repeating event always lists all three choices, with the ones this calendar can't do turned off, so no
    /// choice is silently swapped for another. A single event has one confirm button.
    static func buttons(for question: CalendarRemoveQuestion) -> [Choice] {
        guard question.isRecurring else {
            return [Choice(scope: .thisEvent, title: question.confirmTitle, isEnabled: true)]
        }
        return CalendarRecurrenceScope.removalOptions.map { scope in
            Choice(scope: scope, title: scope.removalTitle, isEnabled: question.availableScopes.contains(scope))
        }
    }

    static func title(for question: CalendarRemoveQuestion) -> String {
        question.isInvite ? String(localized: "Remove event") : String(localized: "Delete event")
    }

    static func message(for question: CalendarRemoveQuestion) -> String {
        guard let note = question.note, !note.isEmpty else { return question.text }
        return question.text + "\n\n" + note
    }
}

/// The edit and delete questions of the calendar window as action sheets. The window model owns the question and
/// rejects a stale or repeated answer, so a button only passes the question's own id back.
struct EventRemovalDialog: ViewModifier {
    let window: CalendarWindowModel

    func body(content: Content) -> some View {
        content.confirmationDialog(window.removeQuestion.map { RemovalDialogContent.title(for: $0) } ?? "",
                                   isPresented: shown, titleVisibility: .visible, presenting: window.removeQuestion) { question in
            ForEach(RemovalDialogContent.buttons(for: question), id: \.scope) { choice in
                Button(choice.title, role: .destructive) {
                    Task { await window.confirmRemove(choice.scope, questionID: question.id) }
                }
                .disabled(!choice.isEnabled)
            }
            Button("Cancel", role: .cancel) { Task { await window.escape() } }
        } message: { question in
            Text(RemovalDialogContent.message(for: question))
        }
    }

    // Why: a tap on a choice must not clear the question before its own answer runs; Cancel is the only way out
    private var shown: Binding<Bool> {
        Binding(get: { window.removeQuestion != nil }, set: { _ in })
    }
}

extension View {
    func eventRemovalDialog(_ window: CalendarWindowModel) -> some View { modifier(EventRemovalDialog(window: window)) }
}
