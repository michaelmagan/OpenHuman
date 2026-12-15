import MailModel
import SwiftUI

/// The reminders row: Google's per-event overrides, up to five. The phone sets no alerts of its own.
struct ReminderRow: View {
    @Binding var reminders: CalendarReminders

    var body: some View {
        NavigationLink {
            ReminderList(reminders: $reminders)
        } label: {
            LabeledContent("Alert", value: EventReminderOptions.title(reminders))
        }
        .accessibilityIdentifier("event.reminders")
    }
}

struct ReminderList: View {
    @Binding var reminders: CalendarReminders
    @Environment(\.touch) private var theme

    var body: some View {
        List {
            Section {
                choice("Calendar default", isOn: reminders == .calendarDefault) { reminders = .calendarDefault }
                choice("None", isOn: reminders == .custom([])) { reminders = .custom([]) }
            }
            Section {
                ForEach(EventReminderOptions.items(reminders)) { item in
                    choice(item.title, isOn: item.isOn) {
                        reminders = EventReminderOptions.toggling(item.reminder, in: reminders)
                    }
                    .disabled(!item.isEnabled)
                }
            } footer: {
                Text("Up to five reminders.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("Alert")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func choice(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(theme.textPrimary)
                Spacer()
                if isOn { Image(systemName: "checkmark").foregroundStyle(theme.accent).accessibilityHidden(true) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
