import MailModel
import SwiftUI

/// The repeat row: the presets Google keeps as one rule, and "Custom" for a rule Mail leaves as it is.
struct RepeatRow: View {
    @Binding var recurrence: [String]

    var body: some View {
        let current = CalendarRepeat.preset(of: recurrence)
        Picker("Repeat", selection: Binding(get: { current },
                                            set: { recurrence = EventRepeatChoices.selecting($0, from: recurrence) })) {
            ForEach(EventRepeatChoices.presets(for: recurrence), id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("event.repeat")
    }
}
