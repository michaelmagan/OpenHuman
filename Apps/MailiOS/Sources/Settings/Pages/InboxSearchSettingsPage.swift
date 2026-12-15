import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

/// Search order, ranking weights, search learning and the message text kept for search.
struct InboxSearchSettingsPage: View {
    let phone: PhoneMail
    @State private var general: GeneralSettingsModel
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _general = State(initialValue: GeneralSettingsModel(environment: phone.environment))
    }

    private var model: SearchRankingModel { phone.environment.searchRanking }
    private var canEditSettings: Bool { general.availability.canEditSettings }

    static let learningNote = "Search learning remembers which conversations you open from search results: only which "
        + "conversation and when, never what it says, on this iPhone only. Opens fade over time. People you write to are "
        + "counted from the mail on this iPhone and never leave it."

    var body: some View {
        Form {
            Section {
                Picker("Sort results by", selection: Binding(get: { model.settings.sort },
                                                             set: { model.setDefaultSort($0) })) {
                    ForEach(SearchSortOrder.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Order")
            } footer: {
                Text("How a new search starts. The switch above the results changes one search.")
            }
            Section {
                Toggle("Download message bodies for search", isOn: binding(general.downloadBodies))
                    .disabled(!canEditSettings)
                Picker("Keep at most", selection: binding(general.bodyMax)) {
                    ForEach(GeneralSettingsModel.bodyCapChoices, id: \.self) {
                        Text(GeneralSettingsModel.bodyCapTitle($0)).tag($0)
                    }
                }
                .disabled(!canEditSettings || !general.downloadBodies.value)
            } header: {
                Text("Message text")
            } footer: {
                Text(GeneralSettingsModel.downloadBodiesNote + " " + general.bodyDiskNote)
            }
            Section {
                Picker("Ranking", selection: Binding(get: { model.settings.preset }, set: { model.setPreset($0) })) {
                    ForEach(SearchRankingPreset.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if model.settings.preset != .classic {
                    ForEach(SearchRankingWeights.Field.allCases, id: \.self) { field in weightRow(field) }
                }
            } header: {
                Text("Most relevant")
            } footer: {
                Text([model.settings.preset.detail, dominanceNote].compactMap { $0 }.joined(separator: " "))
            }
            Section {
                LabeledContent("Opened from search", value: rememberedText)
                Button("Reset Search Learning", role: .destructive) { Task { await model.resetLearning() } }
            } header: {
                Text("Search learning")
            } footer: {
                Text(Self.learningNote)
            }
            Section {
                Button("Reset Order and Ranking") { model.resetAll() }
            } footer: {
                Text("Most relevant, Balanced and every weight as they came.")
            }
            if let error = general.downloadBodies.errorMessage ?? general.bodyMax.errorMessage {
                Section { InboxErrorLine(text: error) }
            }
        }
        .inboxSettingsPage("Search", theme: theme)
        .task {
            general.downloadBodies.start()
            general.bodyMax.start()
            await model.refresh()
        }
    }

    private func weightRow(_ field: SearchRankingWeights.Field) -> some View {
        let text = Self.text(model.shownWeights[field], field: field)
        return VStack(alignment: .leading, spacing: theme.tokens.space1) {
            HStack {
                Text(field.title).font(theme.body).foregroundStyle(theme.textPrimary)
                Spacer(minLength: 0)
                Text(text).font(theme.date).monospacedDigit().foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
                if model.isChanged(field) {
                    Button("Reset") { model.resetWeight(field) }
                        .font(theme.date)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Reset \(field.title)")
                }
            }
            Slider(value: Binding(get: { model.shownWeights[field] }, set: { model.setWeight(field, $0) }),
                   in: field.range, step: field.step)
                .accessibilityLabel(field.title)
                .accessibilityValue(text)
            Text(field.help).font(theme.date).foregroundStyle(theme.textTertiary)
        }
    }

    static func text(_ value: Double, field: SearchRankingWeights.Field) -> String {
        field.isDays ? "\(Int(value.rounded())) days" : String(format: "%.2f", value)
    }

    private var rememberedText: String {
        switch model.rememberedConversations {
        case 0: "None"
        case let n: "\(n)"
        }
    }

    private var dominanceNote: String? {
        guard let weights = model.settings.weights else { return nil }
        return weights.headerLevelsDominate
            ? "Sender and subject matches always rank above matches found only in the text."
            : "With these weights, very recent or often-opened mail can rank above a sender or subject match."
    }

    private func binding<Value>(_ setting: StoredSetting<Value>) -> Binding<Value> {
        Binding(get: { setting.value }, set: { value in Task { await setting.set(value) } })
    }
}
