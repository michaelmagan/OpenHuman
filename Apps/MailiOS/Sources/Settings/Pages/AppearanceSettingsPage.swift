import MailTheme
import MailUI
import SwiftUI

struct AppearanceSettingsPage: View {
    let phone: PhoneMail
    @Environment(ThemeStore.self) private var themes
    @Environment(\.touch) private var theme

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: appearance) {
                    Text("System").tag(AppearanceMode.system)
                    Text("Light").tag(AppearanceMode.light)
                    Text("Dark").tag(AppearanceMode.dark)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.appearance")
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var appearance: Binding<AppearanceMode> {
        Binding(get: { themes.preferences.mode }, set: { mode in
            var next = themes.preferences
            next.mode = mode
            themes.preferences = next
        })
    }
}
