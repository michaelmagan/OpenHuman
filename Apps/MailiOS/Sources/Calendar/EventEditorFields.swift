import MailFeatures
import MailModel
import MailRender
import MailTheme
import SwiftUI

/// The editor as a grouped form: the title, then when, who, where and notes, then the settings most events keep.
/// Which rows show, and which are locked, comes from the event's field rights.
struct EventEditorForm: View {
    let session: EventEditorSession
    @FocusState private var focus: Field?
    @Environment(\.touch) private var theme
    @Environment(\.openURL) private var openURL

    enum Field: Hashable { case title, location }

    var body: some View {
        let form = session.form
        let rights = session.rights
        Form {
            if let summary = rights.summary ?? session.refusal {
                Section {
                    Label(summary, systemImage: "lock")
                        .font(theme.snippet)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityIdentifier("event.rightsSummary")
                }
            }
            Section(footer: lockFooter([.title])) { titleRow(form, rights) }
            Section(footer: lockFooter([.time, .timeZone, .repeats])) { whenRows(form, rights) }
            Section(footer: lockFooter([.guests, .guestPermissions, .meet])) { peopleRows(form, rights) }
            Section(footer: lockFooter([.location, .notes])) { detailRows(form, rights) }
            Section(footer: lockFooter([.calendar, .reminders, .busy, .visibility, .color])) { moreRows(form, rights) }
            if session.asksSendUpdates { Section(footer: sendUpdatesFooter) { sendUpdatesRow } }
            if let note = session.note {
                Section {
                    Text(note)
                        .font(theme.snippet)
                        .foregroundStyle(theme.textDanger)
                        .accessibilityIdentifier("event.note")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .environment(\.timeZone, session.zone)
        .environment(\.calendar, form.calendar)
        .task { if session.isNew, form.title.isEmpty { focus = .title } }
    }

    // MARK: Bindings

    private func binding<Value>(_ path: WritableKeyPath<CalendarEventForm, Value>) -> Binding<Value> {
        Binding(get: { session.form[keyPath: path] }, set: { value in
            var form = session.form
            form[keyPath: path] = value
            session.form = form
        })
    }

    private func edit(_ change: @escaping (inout CalendarEventForm) -> Void) {
        var form = session.form
        change(&form)
        session.form = form
    }

    private func shows(_ field: CalendarFormField, _ form: CalendarEventForm, _ rights: CalendarFieldRights) -> Bool {
        EventEditorFields.shows(field, rights: rights, form: form, meetLink: session.meetLink)
    }

    private func isLocked(_ field: CalendarFormField, _ rights: CalendarFieldRights) -> Bool {
        rights.access(field).reason != nil
    }

    /// The reasons fields in this group are locked, each once, unless the whole form already says so at the top.
    @ViewBuilder
    private func lockFooter(_ fields: [CalendarFormField]) -> some View {
        let rights = session.rights
        let notes = fields.compactMap { EventEditorFields.lockNote($0, rights: rights) }
        let unique = notes.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        if !unique.isEmpty {
            Text(unique.joined(separator: " ")).accessibilityIdentifier("event.lockNote")
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func titleRow(_ form: CalendarEventForm, _ rights: CalendarFieldRights) -> some View {
        if isLocked(.title, rights) {
            Text(form.title).font(theme.headline).foregroundStyle(theme.textPrimary).textSelection(.enabled)
                .accessibilityIdentifier("event.title")
        } else {
            TextField("Add title", text: binding(\.title))
                .font(theme.headline)
                .focused($focus, equals: .title)
                .submitLabel(.next)
                .accessibilityIdentifier("event.title")
        }
    }

    @ViewBuilder
    private func whenRows(_ form: CalendarEventForm, _ rights: CalendarFieldRights) -> some View {
        let locked = isLocked(.time, rights)
        Toggle("All-day", isOn: Binding(get: { session.form.isAllDay }, set: { on in edit { $0.setAllDay(on) } }))
            .disabled(locked)
            .accessibilityIdentifier("event.allDay")
        DatePicker("Starts", selection: Binding(get: { session.form.start }, set: { new in edit { $0.setStart(new) } }),
                   displayedComponents: form.isAllDay ? [.date] : [.date, .hourAndMinute])
            .disabled(locked)
            .accessibilityIdentifier("event.start")
        if form.isAllDay {
            DatePicker("Ends", selection: Binding(get: { session.form.lastDay }, set: { new in edit { $0.setLastDay(new) } }),
                       in: form.start..., displayedComponents: [.date])
                .disabled(locked)
                .accessibilityIdentifier("event.end")
        } else {
            DatePicker("Ends", selection: Binding(get: { session.form.end }, set: { new in edit { $0.setEnd(new) } }),
                       in: form.start..., displayedComponents: [.date, .hourAndMinute])
                .disabled(locked)
                .accessibilityIdentifier("event.end")
        }
        if let length = EventEditorFormat.duration(of: form) {
            Text(length).font(theme.caption).foregroundStyle(theme.textTertiary)
                .accessibilityLabel(Text("Length \(length)"))
        }
        if !form.isAllDay, shows(.timeZone, form, rights) {
            NavigationLink {
                TimeZonePicker(title: String(localized: "Time zone"), chosen: [form.timeZone], pick: { identifier in
                    edit { $0.setTimeZone(identifier) }
                })
            } label: {
                LabeledContent("Time zone", value: EventEditorFormat.zoneTitle(form.timeZone))
            }
            .disabled(isLocked(.timeZone, rights))
            .accessibilityIdentifier("event.timeZone")
        }
        if let second = session.secondTime {
            Text(second).font(theme.caption).foregroundStyle(theme.textTertiary)
        }
        if shows(.repeats, form, rights) {
            RepeatRow(recurrence: binding(\.recurrence))
                .disabled(isLocked(.repeats, rights))
        }
    }

    @ViewBuilder
    private func peopleRows(_ form: CalendarEventForm, _ rights: CalendarFieldRights) -> some View {
        let guests = rights.access(.guests)
        if rights.shows(.guests) {
            GuestEntryRow(session: session)
                .disabled(guests.reason != nil)
        }
        ForEach(form.guests) { guest in
            GuestRow(guest: guest, access: guests, setOptional: { value in edit { $0.setOptional(guest.email, value) } },
                     remove: { edit { $0.removeGuest(guest.email) } })
        }
        if !form.guests.isEmpty, shows(.guestPermissions, form, rights) {
            LabeledContent("Guests can") {
                Menu {
                    Toggle("Modify the event", isOn: binding(\.permissions.canModify))
                    Toggle("Invite others", isOn: binding(\.permissions.canInviteOthers))
                    Toggle("See the guest list", isOn: binding(\.permissions.canSeeGuestList))
                } label: {
                    Text(EventEditorFormat.permissions(form.permissions)).lineLimit(1)
                }
            }
            .disabled(isLocked(.guestPermissions, rights))
            .accessibilityIdentifier("event.guestPermissions")
        }
        if shows(.meet, form, rights) {
            Toggle(isOn: binding(\.wantsMeet)) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Google Meet")
                    if form.wantsMeet, session.meetLink == nil {
                        Text("Link added when saved").font(theme.caption).foregroundStyle(theme.textTertiary)
                    }
                }
            }
            .disabled(isLocked(.meet, rights))
            .accessibilityIdentifier("event.meet")
            if form.wantsMeet, let link = session.meetLink {
                Button("Join Google Meet") { openURL(link) }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("event.joinMeet")
            }
        }
    }

    @ViewBuilder
    private func detailRows(_ form: CalendarEventForm, _ rights: CalendarFieldRights) -> some View {
        if shows(.location, form, rights) {
            TextField("Add location", text: binding(\.location))
                .focused($focus, equals: .location)
                .disabled(isLocked(.location, rights))
                .accessibilityIdentifier("event.location")
        }
        if shows(.notes, form, rights) {
            EventNotesRow(notes: binding(\.notes))
                .disabled(isLocked(.notes, rights))
        }
    }

    @ViewBuilder
    private func moreRows(_ form: CalendarEventForm, _ rights: CalendarFieldRights) -> some View {
        if shows(.calendar, form, rights) { calendarRow(form, rights) }
        if shows(.reminders, form, rights) {
            ReminderRow(reminders: binding(\.reminders)).disabled(isLocked(.reminders, rights))
        }
        if shows(.busy, form, rights) {
            Picker("Show as", selection: binding(\.busy)) {
                ForEach(CalendarBusyStatus.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .disabled(isLocked(.busy, rights))
            .accessibilityIdentifier("event.busy")
        }
        if shows(.visibility, form, rights) {
            Picker("Visibility", selection: binding(\.visibility)) {
                ForEach(CalendarVisibility.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .disabled(isLocked(.visibility, rights))
            .accessibilityIdentifier("event.visibility")
        }
        if shows(.color, form, rights) {
            NavigationLink {
                EventColourList(selection: binding(\.colorID))
            } label: {
                LabeledContent("Colour") {
                    HStack(spacing: theme.tokens.space2) {
                        EventColourDot(id: form.colorID)
                        Text(EventColourChoices.title(form.colorID))
                    }
                }
            }
            .disabled(isLocked(.color, rights))
            .accessibilityIdentifier("event.color")
        }
    }

    @ViewBuilder
    private func calendarRow(_ form: CalendarEventForm, _ rights: CalendarFieldRights) -> some View {
        let choices = session.calendarChoices
        if choices.count > 1, !isLocked(.calendar, rights) {
            Picker("Calendar", selection: Binding(get: { session.selectedCalendar },
                                                  set: { session.chooseCalendar($0) })) {
                ForEach(choices) { Text($0.title).tag($0.id) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("event.calendarPicker")
        } else {
            LabeledContent("Calendar", value: session.calendarName)
                .accessibilityIdentifier("event.calendar")
        }
    }

    private var sendUpdatesRow: some View {
        Picker("Email guests", selection: Binding(get: { session.sendUpdates }, set: { session.sendUpdates = $0 })) {
            ForEach(CalendarSendUpdatesPolicy.options, id: \.self) { Text(CalendarSendUpdatesPolicy.title($0)).tag($0) }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("event.sendUpdates")
    }

    private var sendUpdatesFooter: some View {
        Text(session.isNew ? "Whether Google sends invitations to the guests."
                           : "Whether Google emails the guests about this change.")
    }
}

/// The agenda and notes as text. A description Google keeps as HTML is edited as text and written back so its
/// links and lists survive.
struct EventNotesRow: View {
    @Binding var notes: String
    @State private var parsed: CalendarDescription.Parsed
    @State private var text: String
    @Environment(\.touch) private var theme

    init(notes: Binding<String>) {
        _notes = notes
        let first = CalendarDescription.parse(notes.wrappedValue)
        _parsed = State(initialValue: first)
        _text = State(initialValue: first.editableText)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .frame(minHeight: 96)
                .scrollContentBackground(.hidden)
                .accessibilityLabel("Agenda or notes")
                .accessibilityIdentifier("event.notes")
            if text.isEmpty {
                Text("Add agenda or notes")
                    .foregroundStyle(theme.textTertiary)
                    .padding(.top, 8)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: text) { _, edited in
            notes = CalendarDescription.textToWrite(edited: edited, from: parsed)
        }
    }
}

struct EventColourDot: View {
    let id: String?
    @Environment(\.touch) private var theme

    var body: some View {
        if let ink = EventColourChoices.ink(id, tokens: theme.tokens) {
            Circle().fill(ink.color).frame(width: 14, height: 14).accessibilityHidden(true)
        } else {
            Circle().strokeBorder(theme.textTertiary, lineWidth: 1.5).frame(width: 14, height: 14)
                .accessibilityHidden(true)
        }
    }
}

struct EventColourList: View {
    @Binding var selection: String?
    @Environment(\.touch) private var theme

    var body: some View {
        List {
            ForEach(EventColourChoices.choices(including: selection), id: \.self) { id in
                Button { selection = id } label: {
                    HStack(spacing: theme.tokens.space3) {
                        EventColourDot(id: id)
                        Text(EventColourChoices.title(id)).foregroundStyle(theme.textPrimary)
                        Spacer()
                        if selection == id {
                            Image(systemName: "checkmark").foregroundStyle(theme.accent).accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == id ? .isSelected : [])
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("Colour")
        .navigationBarTitleDisplayMode(.inline)
    }
}
