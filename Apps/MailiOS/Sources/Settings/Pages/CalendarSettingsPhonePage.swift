import MailFeatures
import MailModel
import SwiftUI

/// The wording of the phone's calendar settings, where the shared model's notes speak of a Mac.
enum CalendarSettingsPhoneText {
    static let zoneNote = String(localized: "Shown beside every time in the calendar and in the event editor.")
    static let meetNote = String(localized: "Google Meet only. Each event has its own switch; this is where it starts.")
    static let schedulingNote = String(localized: "Times are suggested from your calendar. Replies open as drafts; nothing is sent until you send it.")
    static let linkNote = String(localized: "Your own booking page, added to suggested-times replies. Mail never makes one up.")
    static let showAllNote = String(localized: "Every connected calendar's events together, each with its account. Off: the calendar of the conversation's own account.")

    static let bufferChoices = [0, 5, 10, 15, 30, 60]
    static let startHours = Array(0..<23)
    static let endHours = Array(1..<25)

    static func bufferTitle(_ minutes: Int) -> String {
        minutes == 0 ? String(localized: "None") : String(localized: "\(minutes) min")
    }

    static func holdTitle(_ kind: CalendarHoldKind) -> String {
        switch kind {
        case .tentative: String(localized: "Tentative")
        case .busy: String(localized: "Busy")
        }
    }

    static func hourTitle(_ hour: Int) -> String { String(format: "%02d:00", hour) }

    /// A link typed here: empty clears it; otherwise it is kept as typed, trimmed.
    static func link(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Calendar settings: the connection, time zones, new-event defaults and the scheduling replies.
struct CalendarSettingsPhonePage: View {
    let phone: PhoneMail
    @Environment(\.touch) private var theme

    private var model: CalendarSettingsModel { PhoneCalendarConnection.model(for: phone) }

    var body: some View {
        let model = model
        List {
            Section {
                CalendarSettingsRow(phone: phone)
            } footer: {
                if !model.isConfigured { Text(CalendarSettingsModel.unavailableNote) }
            }
            if model.calendarInboxes.count > 1 {
                Section {
                    Toggle("Show all calendars", isOn: Binding(get: { model.showAll.value },
                                                               set: { on in Task { await model.showAll.set(on) } }))
                        .frame(minHeight: 44).disabled(!model.canChangeZone)
                        .accessibilityIdentifier("settings.calendar.showAll")
                } footer: { Text(CalendarSettingsPhoneText.showAllNote) }
            }
            Section {
                Picker("Second time zone", selection: Binding(
                    get: { model.secondTimeZone.value ?? "" },
                    set: { value in Task { await model.setSecondTimeZone(value.isEmpty ? nil : value) } })) {
                    ForEach(model.zoneChoices()) { choice in Text(verbatim: choice.title).tag(choice.id) }
                }
                .frame(minHeight: 44).disabled(!model.canChangeZone)
                .accessibilityIdentifier("settings.calendar.secondZone")
                if let problem = model.secondTimeZone.errorMessage {
                    Text(verbatim: problem).font(theme.caption).foregroundStyle(theme.textDanger)
                }
            } header: { Text("Time zones") } footer: { Text(CalendarSettingsPhoneText.zoneNote) }
            Section {
                Toggle("Add a Google Meet link", isOn: Binding(get: { model.addMeetLink.value },
                                                               set: { on in Task { await model.setAddMeetLink(on) } }))
                    .frame(minHeight: 44).disabled(!model.canChangeMeetDefault)
                    .accessibilityIdentifier("settings.calendar.addMeetLink")
                if let problem = model.addMeetLink.errorMessage {
                    Text(verbatim: problem).font(theme.caption).foregroundStyle(theme.textDanger)
                }
            } header: { Text("New events") } footer: { Text(CalendarSettingsPhoneText.meetNote) }
            Section {
                Toggle("Suggest times when someone proposes one",
                       isOn: Binding(get: { model.suggestReplyTimes.value },
                                     set: { on in Task { await model.suggestReplyTimes.set(on) } }))
                    .frame(minHeight: 44).accessibilityIdentifier("settings.calendar.suggestReplyTimes")
                Toggle("Offer to move conflicting meetings",
                       isOn: Binding(get: { model.offerMoves.value },
                                     set: { on in Task { await model.offerMoves.set(on) } }))
                    .frame(minHeight: 44).accessibilityIdentifier("settings.calendar.offerMoves")
                hoursPickers(model)
                Picker("Travel buffer", selection: Binding(get: { model.bufferMinutes.value },
                                                           set: { value in Task { await model.bufferMinutes.set(value) } })) {
                    ForEach(CalendarSettingsPhoneText.bufferChoices, id: \.self) {
                        Text(CalendarSettingsPhoneText.bufferTitle($0)).tag($0)
                    }
                }
                .frame(minHeight: 44).accessibilityIdentifier("settings.calendar.buffer")
                Picker("Accepted times go on the calendar as",
                       selection: Binding(get: { model.acceptedHoldKind.value },
                                          set: { value in Task { await model.acceptedHoldKind.set(value) } })) {
                    ForEach(CalendarHoldKind.allCases, id: \.self) { Text(CalendarSettingsPhoneText.holdTitle($0)).tag($0) }
                }
                .frame(minHeight: 44).accessibilityIdentifier("settings.calendar.holdKind")
                VStack(alignment: .leading, spacing: theme.tokens.space1) {
                    Text("Scheduling link").font(theme.body)
                    TextField("https://", text: Binding(
                        get: { model.schedulingLink.value ?? "" },
                        set: { text in
                            let link = CalendarSettingsPhoneText.link(from: text)
                            Task { await model.schedulingLink.set(link) }
                        }))
                        .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().frame(minHeight: 44)
                        .accessibilityLabel("Scheduling link")
                        .accessibilityIdentifier("settings.calendar.schedulingLink")
                }
            } header: { Text("Scheduling replies") } footer: {
                Text(CalendarSettingsPhoneText.schedulingNote + " " + CalendarSettingsPhoneText.linkNote)
            }
        }
        .phoneGroupedForm()
        .navigationTitle("Calendar")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.start() }
    }

    private func hoursPickers(_ model: CalendarSettingsModel) -> some View {
        Group {
            Picker("Working hours start", selection: Binding(get: { model.workdayStart.value },
                                                             set: { value in Task { await model.workdayStart.set(value) } })) {
                ForEach(CalendarSettingsPhoneText.startHours, id: \.self) { Text(CalendarSettingsPhoneText.hourTitle($0)).tag($0) }
            }
            .frame(minHeight: 44).accessibilityIdentifier("settings.calendar.workStart")
            Picker("Working hours end", selection: Binding(get: { model.workdayEnd.value },
                                                           set: { value in Task { await model.workdayEnd.set(value) } })) {
                ForEach(CalendarSettingsPhoneText.endHours, id: \.self) { Text(CalendarSettingsPhoneText.hourTitle($0)).tag($0) }
            }
            .frame(minHeight: 44).accessibilityIdentifier("settings.calendar.workEnd")
        }
    }
}
