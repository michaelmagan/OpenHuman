import MailFeatures
import MailModel
import SwiftUI

/// The event editor presented as its own sheet: a new event, an event from a conversation, or an existing event.
struct EventEditorSheet: View {
    let phone: PhoneMail
    let route: PhoneEventEditorRoute
    @State private var session: EventEditorSession?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let session {
                EventEditorScreen(session: session, embedded: false, onDone: { dismiss() })
            } else if phone.environment.calendarWindow == nil {
                EditorMessage(title: String(localized: "No calendar here"),
                              detail: String(localized: "Connect Google Calendar in Settings."),
                              close: { dismiss() })
            } else {
                ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Why: the sheet owns the session, so a push inside it (time zone, alerts) does not end the edit
        .onDisappear { session?.finish() }
        .task {
            guard session == nil, let window = phone.environment.calendarWindow else { return }
            let made = EventEditorSession(window: window, origin: Self.origin(for: route, window: window))
            session = made
            await made.start()
        }
    }

    static func origin(for route: PhoneEventEditorRoute, window: CalendarWindowModel) -> EventEditorSession.Origin {
        if let id = route.eventID {
            return .existing(eventID: id, calendarKey: route.calendarKey, around: route.start)
        }
        if route.adoptsDraft { return .adoptedDraft }
        if let thread = route.thread { return .fromThread(thread) }
        let start = route.start ?? PhoneCalendarPresentation.newEventStart(now: window.now(), focusDay: window.focusDay,
                                                                          period: window.period, calendar: window.calendar)
        return .newEvent(start: start)
    }
}

/// The editor's own screen: the form, Cancel and Save, and the questions a save can ask. It also sits inside the
/// event's detail, where Cancel goes back to the detail with the edits undone.
struct EventEditorScreen: View {
    let session: EventEditorSession
    let embedded: Bool
    let onDone: () -> Void
    @State private var asksDiscard = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    var body: some View {
        content
            .navigationTitle(session.isNew ? "New event" : "Edit event")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(session.phase == .ready ? "Cancel" : "Close", action: cancel)
                        .accessibilityIdentifier("event.cancel")
                }
                if session.phase == .ready {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { Task { await session.save() } } label: {
                            if session.isSaving { ProgressView() } else { Text("Save").fontWeight(.semibold) }
                        }
                        .disabled(!session.canSave)
                        .accessibilityIdentifier("event.save")
                    }
                }
            }
            .interactiveDismissDisabled(session.hasChanges)
            .onChange(of: session.isDone) { _, done in if done { onDone() } }
            .confirmationDialog("Discard changes?", isPresented: $asksDiscard, titleVisibility: .visible) {
                Button("Discard changes", role: .destructive, action: discard)
                Button("Keep editing", role: .cancel) {}
            }
            .confirmationDialog(session.scopeQuestion?.text ?? "", isPresented: scopeBinding, titleVisibility: .visible) {
                ForEach(session.scopeQuestion?.scopes ?? [], id: \.self) { scope in
                    Button(scope.title) { Task { await session.answer(scope) } }
                }
                Button("Cancel", role: .cancel) { Task { await session.dismissScopeQuestion() } }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch session.phase {
        case .starting:
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity).background(theme.window)
        case .missing:
            EditorMessage(title: String(localized: "Not on your calendar"),
                          detail: String(localized: "This event isn't on your calendar any more."), close: cancel)
        case .readOnly(let reason):
            EditorMessage(title: String(localized: "Can't edit here"), detail: reason, close: cancel)
        case .ready:
            EventEditorForm(session: session)
        }
    }

    private var scopeBinding: Binding<Bool> {
        // Why: the model owns the question; the dialog's own dismissal is the Cancel button below, so a tap on a
        // scope can't race a second dismissal
        Binding(get: { session.scopeQuestion != nil }, set: { _ in })
    }

    private func cancel() {
        if session.phase == .ready, session.hasChanges {
            asksDiscard = true
        } else {
            discard()
        }
    }

    private func discard() {
        if embedded, !session.isNew { session.revertEdits() } else { session.cancel() }
        dismiss()
    }
}

struct EditorMessage: View {
    let title: String
    let detail: String
    let close: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(spacing: theme.tokens.space3) {
            Text(title).font(theme.headline).foregroundStyle(theme.textPrimary)
            Text(detail).font(theme.snippet).foregroundStyle(theme.textSecondary).multilineTextAlignment(.center)
            Button("Close", action: close).buttonStyle(.bordered).frame(minHeight: 44)
        }
        .padding(theme.tokens.space8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.window)
    }
}
