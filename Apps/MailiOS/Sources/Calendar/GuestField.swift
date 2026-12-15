import MailFeatures
import MailModel
import OpenHumanCore
import SwiftUI

/// The guest entry and the guest rows of the editor. What is typed is the model's pending guest, so Save adds an
/// address still in the field and stops, with a reason, on text that isn't one.
struct GuestEntryRow: View {
    let session: EventEditorSession
    @State private var suggestions: [EmailAddress] = []
    @State private var note: String?
    @FocusState private var focused: Bool
    @Environment(\.touch) private var theme

    private var typed: Binding<String> {
        Binding(get: { session.pendingGuest }, set: { session.pendingGuest = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            TextField("Add guests", text: typed)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit(commitTyped)
                .onChange(of: session.pendingGuest) { _, text in
                    if text.hasSuffix(",") || (text.hasSuffix(" ") && text.contains("@")) { commitTyped() }
                }
                .onChange(of: focused) { _, now in if !now { commitTyped() } }
                .onChange(of: session.pendingGuestNote) { _, why in
                    guard let why else { return }
                    focused = true
                    AccessibilityNotification.Announcement(why).post()
                }
                .accessibilityIdentifier("event.addGuest")
            if let why = note ?? session.pendingGuestNote {
                Label(why, systemImage: "exclamationmark.triangle")
                    .font(theme.snippet)
                    .foregroundStyle(theme.textWarning)
                    .accessibilityIdentifier("event.guestNote")
            }
            ForEach(shownSuggestions, id: \.email) { person in
                Button { add(person) } label: {
                    HStack(spacing: theme.tokens.space3) {
                        AvatarView(name: person.name, email: person.email, size: 28)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(person.name ?? person.email).foregroundStyle(theme.textPrimary).lineLimit(1)
                            if person.name != nil {
                                Text(person.email).font(theme.caption).foregroundStyle(theme.textTertiary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Add \(person.name ?? person.email)"))
            }
        }
        .task(id: session.pendingGuest) { await suggest(session.pendingGuest) }
    }

    private var shownSuggestions: [EmailAddress] {
        let have = Set(session.form.guests.map(\.id))
        return suggestions.filter { !have.contains($0.email.lowercased()) }
    }

    private func suggest(_ text: String) async {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !query.contains(",") else {
            suggestions = []
            return
        }
        // Why: a keystroke replaces this task, so only the last of a quick burst asks
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        let found = await session.suggestGuests(query)
        guard !Task.isCancelled else { return }
        suggestions = found
    }

    private func add(_ person: EmailAddress) {
        var form = session.form
        form.addGuest(person)
        session.form = form
        session.pendingGuest = ""
        suggestions = []
        note = nil
    }

    private func commitTyped() {
        guard let result = GuestEntry.commit(session.pendingGuest, into: session.form) else {
            note = CalendarPendingGuest.notAnAddress
            return
        }
        note = nil
        guard result.clears else { return }
        session.form = result.form
        session.pendingGuest = ""
        suggestions = []
    }
}

/// What typing in the guest field does, apart from the view.
enum GuestEntry {
    struct Result: Equatable {
        var form: CalendarEventForm
        /// The field empties: something was typed and every address in it is now a guest.
        var clears: Bool
    }

    /// The form with the typed addresses added, or nil when part of the text is not an address. Nothing typed
    /// changes nothing.
    static func commit(_ typed: String, into form: CalendarEventForm) -> Result? {
        guard let addresses = CalendarPendingGuest.addresses(in: typed) else { return nil }
        guard !addresses.isEmpty else { return Result(form: form, clears: false) }
        var made = form
        for address in addresses { made.addGuest(address) }
        return Result(form: made, clears: true)
    }
}

struct GuestRow: View {
    let guest: CalendarGuest
    let access: CalendarFieldAccess
    let setOptional: (Bool) -> Void
    let remove: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        HStack(spacing: theme.tokens.space3) {
            AvatarView(name: guest.name, email: guest.email, size: 32)
            VStack(alignment: .leading, spacing: 0) {
                Text(guest.name ?? guest.email).foregroundStyle(theme.textPrimary).lineLimit(1).truncationMode(.middle)
                if let second = EventEditorFormat.secondLine(guest) {
                    Text(second).font(theme.caption).foregroundStyle(theme.textSecondary).lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: theme.tokens.space2)
            if guest.isOptional {
                Text("optional").font(theme.caption).foregroundStyle(theme.textTertiary)
            }
            if access == .editable {
                Menu {
                    Toggle("Optional", isOn: Binding(get: { guest.isOptional }, set: setOptional))
                    Button("Remove", role: .destructive, action: remove)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Options for \(guest.name ?? guest.email)"))
            }
        }
        .frame(minHeight: 44)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if access == .editable { Button("Remove", role: .destructive, action: remove) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(EventEditorFormat.spoken(guest))
    }
}
