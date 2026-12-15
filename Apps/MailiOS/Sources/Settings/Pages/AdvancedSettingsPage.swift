import MailFeatures
import SwiftUI

struct AdvancedSettingsPage: View {
    let phone: PhoneMail
    @Environment(\.touch) private var theme

    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: SettingsPage.version)
                LabeledContent("Build", value: BuildFlavor.name)
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }
}
