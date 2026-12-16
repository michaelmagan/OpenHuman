import MailFeatures
import MailModel
import MailRender
import SwiftUI
import UIKit

/// An event from the calendar, with its answer, guests, notes and the ways to change or remove it.
struct EventDetailSheet: View {
    let phone: PhoneMail
    let event: PhoneEventRef

    private enum Phase { case loading, shown, missing }

    @State private var phase: Phase = .loading
    @State private var editor: EventEditorSession?
    @State private var openedWindow = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var window: CalendarWindowModel? { phone.environment.calendarWindow }

    var body: some View {
        NavigationStack {
            content
                .background(theme.window)
                .navigationTitle("Event")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if let card = window?.card, phase == .shown, EventDetailActions.editsInPlace(card) {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { window?.closeCard() }.accessibilityIdentifier("event.cancel")
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") { Task { await window?.saveCard() } }.fontWeight(.semibold)
                                .disabled(!card.hasChanges).accessibilityIdentifier("event.save")
                        }
                    } else {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { dismiss() }.accessibilityIdentifier("event.close")
                        }
                        if let card = window?.card, phase == .shown {
                            ToolbarItem(placement: .primaryAction) { actionsMenu(card) }
                        }
                    }
                }
                .navigationDestination(isPresented: editing) {
                    if let editor {
                        EventEditorScreen(session: editor, embedded: true, onDone: editorDone)
                    }
                }
        }
        .task { await load() }
        .onChange(of: window?.card == nil) { _, gone in
            if gone, phase == .shown, editor == nil { dismiss() }
        }
        // Why: on the stack, not the root view, so pushing the editor does not close the card
        .onDisappear { leave() }
        .modifier(DetailDialogs(phone: phone))
        .confirmationDialog(inPlaceScopeQuestion?.text ?? "", isPresented: inPlaceScopeShown, titleVisibility: .visible) {
            // Why: these calendars change one event of a series at a time; the window answers "all" with a note
            Button("This event") { Task { await window?.answerScope(.thisEvent) } }
            Button("All events") { Task { await window?.answerScope(.allEvents) } }
            Button("Cancel", role: .cancel) { Task { await window?.escape() } }
        }
    }

    // The save question of an in-place edit; the editor's own form answers its question in its own dialog
    private var inPlaceScopeQuestion: CalendarScopeQuestion? {
        guard editor == nil, let window, let card = window.card, card.form == nil,
              let question = window.scopeQuestion, question.action == .save else { return nil }
        return question
    }

    private var inPlaceScopeShown: Binding<Bool> {
        Binding(get: { inPlaceScopeQuestion != nil }, set: { _ in })
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .missing:
            EditorMessage(title: String(localized: "Not on your calendar"),
                          detail: String(localized: "This event isn't on your calendar any more."),
                          close: { dismiss() })
        case .shown:
            if let window, let card = window.card {
                EventDetailBody(phone: phone, window: window, card: card, editsInPlace: EventDetailActions.editsInPlace(card))
            }
        }
    }

    // MARK: Loading and leaving

    private func load() async {
        guard phase == .loading else { return }
        guard let window else { phase = .missing; return }
        if let card = window.card, card.event.copyKey == event.eventID || card.event.id == event.eventID {
            phase = .shown
            return
        }
        if !window.isOpen {
            await window.open(nil, around: event.day)
            openedWindow = true
        }
        guard let found = PhoneEventLookup.find(event.eventID, calendarKey: event.calendarKey, in: window) else {
            phase = .missing
            return
        }
        window.openEvent(found)
        phase = window.card == nil ? .missing : .shown
    }

    private func leave() {
        guard let window, phase != .loading else { return }
        if editor == nil, window.card != nil, window.removeQuestion == nil { window.closeCard() }
        if openedWindow { window.stepAside() }
        openedWindow = false
    }

    // MARK: Editing

    private var editing: Binding<Bool> {
        Binding(get: { editor != nil }, set: { if !$0 { editor = nil } })
    }

    private func edit() {
        guard let window else { return }
        let session = EventEditorSession(window: window, origin: .existing(eventID: event.eventID, calendarKey: event.calendarKey,
                                                                           around: event.day))
        editor = session
        Task { await session.start() }
    }

    private func duplicate() {
        guard let window else { return }
        Task {
            await window.duplicateCardEvent()
            let session = EventEditorSession(window: window, origin: .adoptedDraft)
            editor = session
            await session.start()
        }
    }

    private func editorDone() {
        editor = nil
        if window?.card == nil { dismiss() }
    }

    // MARK: Menu

    private func actionsMenu(_ card: CalendarEventCard) -> some View {
        let details = EventDetailActions.self
        return Menu {
            if details.canEdit(card) { Button("Edit", systemImage: "pencil", action: edit) }
            if details.canDuplicate(card) { Button("Duplicate", systemImage: "plus.square.on.square", action: duplicate) }
            if let link = card.event.meetLink {
                Button("Copy Meet link", systemImage: "link") { UIPasteboard.general.url = link }
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("event.more")
    }
}

/// The remove question and the notices, shared by the detail's states.
private struct DetailDialogs: ViewModifier {
    let phone: PhoneMail

    func body(content: Content) -> some View {
        if let window = phone.environment.calendarWindow {
            content.eventRemovalDialog(window).calendarToasts(phone)
        } else {
            content.calendarToasts(phone)
        }
    }
}

/// The scrolling detail: when, where, who, notes, then the answer and removal buttons.
struct EventDetailBody: View {
    let phone: PhoneMail
    let window: CalendarWindowModel
    let card: CalendarEventCard
    var editsInPlace = false
    @Environment(\.touch) private var theme

    private var details: CalendarEventDetails {
        CalendarEventDetails(event: card.event, timeZone: window.cardTimeZone,
                             calendarName: card.calendarKey.isEmpty ? window.sidebar.providerName : card.calendarKey,
                             calendarKey: card.calendarKey,
                             myAddresses: card.calendarKey.isEmpty ? [] : [card.calendarKey],
                             myResponse: card.response)
    }

    var body: some View {
        let details = details
        ScrollView {
            VStack(alignment: .leading, spacing: theme.tokens.space4) {
                if editsInPlace, card.canEditDetails { titleField } else { header(details) }
                if !card.copies.isEmpty { copies }
                if editsInPlace, card.canMove { timeFields } else { whenRow(details) }
                if let link = details.joinLink { joinRow(link) }
                if editsInPlace, card.canEditDetails {
                    locationField
                } else if let place = details.location {
                    placeRow(place)
                }
                if !details.guests.isEmpty { guestsSection(details) }
                if editsInPlace, card.canEditDetails {
                    notesField
                } else if let notes = details.notes {
                    notesRow(notes)
                }
                if editsInPlace, let reason = card.reason, !card.canMove || !card.canEditDetails {
                    Text(verbatim: reason).font(theme.caption).foregroundStyle(theme.textSecondary)
                        .accessibilityIdentifier("event.locked")
                }
                calendarRow(details)
                answerSection(details)
                if let note = card.note {
                    Text(verbatim: note).font(theme.snippet).foregroundStyle(theme.textWarning)
                        .accessibilityIdentifier("event.note")
                }
                removalButton
            }
            .padding(theme.tokens.space4)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    // MARK: Fields of an in-place edit

    private func edited<Value>(_ path: WritableKeyPath<CalendarEventCard, Value>) -> Binding<Value> {
        Binding(get: { (window.card ?? card)[keyPath: path] }, set: { window.card?[keyPath: path] = $0 })
    }

    private var startBinding: Binding<Date> {
        Binding(get: { (window.card ?? card).start }, set: { start in
            guard let current = window.card else { return }
            window.card = EventDetailActions.moved(current, start: start)
        })
    }

    private var titleField: some View {
        TextField("Title", text: edited(\.title), axis: .vertical).font(theme.title)
            .textFieldStyle(.roundedBorder).frame(minHeight: 44)
            .accessibilityIdentifier("event.titleField")
    }

    private var timeFields: some View {
        let zone = window.cardTimeZone
        return VStack(alignment: .leading, spacing: theme.tokens.space2) {
            DatePicker("Starts", selection: startBinding).environment(\.timeZone, zone)
            DatePicker("Ends", selection: edited(\.end), in: (window.card ?? card).start...).environment(\.timeZone, zone)
        }
        .font(theme.body)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("event.timeFields")
    }

    private var locationField: some View {
        Label { TextField("Location", text: edited(\.location)).font(theme.body) } icon: {
            Image(systemName: "mappin.and.ellipse")
        }
        .frame(minHeight: 44)
        .accessibilityIdentifier("event.locationField")
    }

    private var notesField: some View {
        TextEditor(text: edited(\.notes)).font(theme.snippet).frame(minHeight: 120)
            .scrollContentBackground(.hidden)
            .padding(theme.tokens.space2)
            .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD, style: .continuous).fill(theme.sunken))
            .accessibilityLabel("Agenda or notes")
            .accessibilityIdentifier("event.notesField")
    }

    // MARK: Rows

    private func header(_ details: CalendarEventDetails) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space3) {
            Circle()
                .fill(CalendarEventStyle(colorIndex: details.colorIndex, isDeclined: false, isInvited: false,
                                         isTentative: false, isPast: false, tokens: theme.tokens).bar)
                .frame(width: 12, height: 12).accessibilityHidden(true)
            Text(verbatim: details.title).font(theme.title).foregroundStyle(theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .accessibilityAddTraits(.isHeader).accessibilityIdentifier("event.title")
        }
    }

    private func whenRow(_ details: CalendarEventDetails) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: details.dayText).font(theme.body).foregroundStyle(theme.textPrimary)
            if let time = details.timeText { Text(verbatim: time).font(theme.body).foregroundStyle(theme.textPrimary) }
            ForEach([details.zoneText, details.eventZoneText, details.repeatText].compactMap { $0 }, id: \.self) { line in
                Text(verbatim: line).font(theme.snippet).foregroundStyle(theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(details.spokenTime)
        .accessibilityIdentifier("event.when")
    }

    private func joinRow(_ link: URL) -> some View {
        Link(destination: link) {
            VStack(spacing: 2) {
                Label("Join", systemImage: "video").font(theme.bodyStrong)
                Text(verbatim: EventDetailActions.shortLink(link)).font(theme.caption).lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(theme.onAccent)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.vertical, theme.tokens.space1)
            .background(Capsule().fill(theme.accent))
        }
        .accessibilityIdentifier("event.join")
    }

    private func placeRow(_ place: String) -> some View {
        Group {
            if let url = EventDetailActions.placeURL(place) {
                Link(destination: url) { placeLabel(place).foregroundStyle(theme.textLink) }
            } else {
                placeLabel(place).foregroundStyle(theme.textPrimary)
            }
        }
        .accessibilityIdentifier("event.place")
    }

    private func placeLabel(_ place: String) -> some View {
        Label { Text(verbatim: place).font(theme.body).multilineTextAlignment(.leading) } icon: {
            Image(systemName: "mappin.and.ellipse")
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    private func guestsSection(_ details: CalendarEventDetails) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            Text(verbatim: details.guestSummary ?? String(localized: "Guests")).font(theme.bodyStrong)
                .foregroundStyle(theme.textPrimary).accessibilityAddTraits(.isHeader)
            ForEach(details.guests) { guest in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: guest.line).font(theme.snippet).foregroundStyle(theme.textPrimary)
                        if guest.isOrganizer {
                            Text("Organizer").font(theme.caption).foregroundStyle(theme.textSecondary)
                        } else if guest.isOptional {
                            Text("Optional").font(theme.caption).foregroundStyle(theme.textSecondary)
                        }
                    }
                    Spacer(minLength: theme.tokens.space2)
                    if let answer = guest.responseText {
                        Text(verbatim: answer).font(theme.caption).foregroundStyle(theme.textSecondary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(guest.spokenText)
            }
            if let note = details.guestListNote {
                Text(verbatim: note).font(theme.caption).foregroundStyle(theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("event.guests")
    }

    private func notesRow(_ notes: CalendarDescription.Parsed) -> some View {
        Text(CalendarDescription.attributed(notes.document)).font(theme.snippet).foregroundStyle(theme.textPrimary)
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("event.notes")
    }

    private func calendarRow(_ details: CalendarEventDetails) -> some View {
        Label { Text(verbatim: details.calendarName).font(theme.snippet) } icon: { Image(systemName: "calendar") }
            .foregroundStyle(theme.textSecondary).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("event.calendar")
    }

    // MARK: Copies on several calendars

    private var copies: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space3) {
            Text("On \(card.copies.count) of your calendars").font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            ForEach(card.copies) { row in copyRow(row) }
            if let note = card.copiesNote {
                Text(verbatim: note).font(theme.caption).foregroundStyle(theme.textWarning)
            }
        }
        .padding(theme.tokens.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD, style: .continuous).fill(theme.sunken))
        .accessibilityIdentifier("event.copies")
    }

    private func copyRow(_ row: CalendarCopyRow) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: row.account).font(theme.snippet).foregroundStyle(theme.textPrimary).lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: Self.statusLine(row)).font(theme.caption).foregroundStyle(theme.textSecondary)
            }
            .accessibilityElement(children: .combine)
            if row.canRespond {
                RSVPButtons(selected: row.response, idPrefix: "event.copy.\(row.account)") { choice in
                    Task { await window.respond(choice, onCopy: row.id) }
                }
            }
            if row.canRemove {
                Button("Remove from \(row.account)", role: .destructive) { window.askToRemoveCardEvent(copy: row.id) }
                    .font(theme.snippet).frame(minHeight: 44)
            }
        }
    }

    static func statusLine(_ row: CalendarCopyRow) -> String {
        var parts = [row.status]
        if let time = row.timeText { parts.append(String(localized: "shows \(time)")) }
        if row.receivesChanges { parts.append(String(localized: "changes are saved here")) }
        return parts.joined(separator: " · ")
    }

    // MARK: Answer and removal

    @ViewBuilder
    private func answerSection(_ details: CalendarEventDetails) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            if EventDetailActions.answersInFooter(card) {
                RSVPButtons(selected: card.response) { choice in Task { await window.respond(choice) } }
            }
            if let text = details.answerText, card.copies.isEmpty {
                Text(verbatim: text).font(theme.snippet).foregroundStyle(theme.textSecondary)
            }
            if let text = details.organizerText {
                Text(verbatim: text).font(theme.caption).foregroundStyle(theme.textSecondary)
            }
            if card.event.hidesMyResponse, details.answerText == nil {
                Text(verbatim: CalendarEvent.responseNotShown).font(theme.caption).foregroundStyle(theme.textSecondary)
            }
        }
    }

    @ViewBuilder
    private var removalButton: some View {
        let removal = EventDetailActions.removal(for: card)
        if let title = EventDetailActions.removalTitle(removal, card: card) {
            Button(role: .destructive) {
                switch removal {
                case .decline: Task { await window.declineInsteadOfDelete() }
                default: window.askToRemoveCardEvent()
                }
            } label: {
                Text(verbatim: title).font(theme.bodyStrong).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("event.remove")
            if case .decline(let why) = removal {
                Text(verbatim: why).font(theme.caption).foregroundStyle(theme.textSecondary)
            }
        }
    }
}
