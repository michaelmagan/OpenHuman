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
            Section("Accent") {
                accentRow
            }
            Section {
                Picker("Density", selection: density) {
                    Text("Compact").tag(ThemeDensity.compact)
                    Text("Default").tag(ThemeDensity.default)
                    Text("Comfortable").tag(ThemeDensity.comfortable)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.appearance.density")
            } header: {
                Text("Density")
            } footer: {
                Text("Rows and message cards tighten or open up together.")
            }
            Section("Reader text") {
                HStack(spacing: 12) {
                    Image(systemName: "textformat.size.smaller").accessibilityHidden(true)
                    Slider(value: readerSize, in: ThemePreferences.readerTextSizeRange, step: 1)
                        .accessibilityLabel("Reader text size")
                        .accessibilityValue("\(Int(readerSize.wrappedValue)) points")
                    Image(systemName: "textformat.size.larger").accessibilityHidden(true)
                    Text("\(Int(readerSize.wrappedValue))")
                        .monospacedDigit()
                        .frame(minWidth: 28, alignment: .trailing)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(theme.textSecondary)
            }
            Section {
                Button("Reset appearance", role: .destructive) { themes.resetPreferences() }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var accentRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                ForEach(themes.library.accentIDs, id: \.self) { id in
                    let preview = themes.resolve(
                        ThemePreferences(lightThemeID: themes.resolved.themeID, darkThemeID: themes.resolved.themeID,
                                         accentID: id),
                        appearance: themes.resolved.appearance)
                    let selected = themes.resolved.accentID == id
                    let name = Self.accentName(id)
                    Button { setAccent(id) } label: {
                        VStack(spacing: 6) {
                            Circle().fill(preview.tokens.accentFill.color)
                                .frame(width: 32, height: 32)
                                .overlay(Circle().stroke(selected ? theme.textPrimary : .clear, lineWidth: 2).padding(-4))
                            Text(name).font(theme.caption).foregroundStyle(theme.textSecondary)
                        }
                        .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(name) accent")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.vertical, 8)
        }
    }

    static func accentName(_ id: String) -> String {
        id.prefix(1).uppercased() + id.dropFirst()
    }

    private func update(_ change: (inout ThemePreferences) -> Void) {
        var next = themes.preferences
        change(&next)
        themes.preferences = next
    }

    private func setAccent(_ id: String) { update { $0.accentID = id } }

    private var appearance: Binding<AppearanceMode> {
        Binding(get: { themes.preferences.mode }, set: { mode in update { $0.mode = mode } })
    }

    private var density: Binding<ThemeDensity> {
        Binding(get: { themes.preferences.density }, set: { value in update { $0.density = value } })
    }

    private var readerSize: Binding<Double> {
        Binding(get: { themes.resolved.typeReader.size }, set: { value in update { $0.readerTextSize = value.rounded() } })
    }
}
