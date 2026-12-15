import MailFeatures
import MailModel
import SwiftUI

/// Which calendars the screen shows: one toggle per account's calendar, in its colour.
struct CalendarSourcesSheet: View {
    let phone: PhoneMail
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    var body: some View {
        let window = phone.environment.calendarWindow
        NavigationStack {
            List {
                Section {
                    if let window, !window.sources.isEmpty {
                        ForEach(window.sources) { source in
                            Toggle(isOn: Binding(get: { source.isVisible },
                                                 set: { visible in Task { await window.setVisible(source.key, visible) } })) {
                                HStack(spacing: theme.tokens.space3) {
                                    Circle().fill(CalendarPalette.dot(source.colorIndex, theme: theme))
                                        .frame(width: 12, height: 12)
                                        .accessibilityHidden(true)
                                    Text(source.title.isEmpty ? String(localized: "Calendar") : source.title)
                                        .foregroundStyle(theme.textPrimary)
                                }
                            }
                            .frame(minHeight: 44)
                        }
                    } else {
                        Text("No calendars yet")
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                Section {
                    Button("Google Calendar accounts") { phone.presentNested(.calendarConnect) }
                        .frame(minHeight: 44)
                }
            }
            .scrollContentBackground(.hidden)
            .background(theme.window)
            .navigationTitle("Calendars")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
