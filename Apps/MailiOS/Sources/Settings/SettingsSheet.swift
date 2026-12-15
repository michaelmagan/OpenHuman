import MailFeatures
import MailTheme
import MailUI
import SwiftUI

/// Settings as a list of pages. Each page is its own file in `Pages/`.
struct SettingsSheet: View {
    let phone: PhoneMail
    @State private var path: [SettingsPage]
    @Environment(\.touch) private var theme

    init(phone: PhoneMail, initialPage: SettingsPage? = nil) {
        self.phone = phone
        _path = State(initialValue: initialPage.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(SettingsPage.Grouping.allCases, id: \.self) { group in
                    Section {
                        ForEach(group.pages) { page in
                            NavigationLink(value: page) {
                                Label(page.title, systemImage: page.symbol)
                                    .foregroundStyle(theme.textPrimary)
                            }
                            .accessibilityIdentifier("settings.page.\(page.rawValue)")
                        }
                    }
                }
                Section {
                    LabeledContent("Version", value: SettingsPage.version)
                    LabeledContent("Build", value: BuildFlavor.name)
                }
            }
            .scrollContentBackground(.hidden)
            .background(theme.window)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: SettingsPage.self) { page in
                page.destination(phone: phone)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { phone.dismiss(.settings) }
                }
            }
        }
    }
}

extension SettingsPage {
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }
}
