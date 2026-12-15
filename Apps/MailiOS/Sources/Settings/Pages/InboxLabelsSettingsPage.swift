import MailFeatures
import MailModel
import MailTheme
import MailUI
import Observation
import OpenHumanCore
import SwiftUI

/// The labels of one account: the user's own labels with their counts, and a way to make a new one.
@MainActor @Observable
final class InboxLabelsModel {
    private(set) var labels: [LabelInfo] = []
    private(set) var errorMessage: String?
    private(set) var isCreating = false
    let canCreate: Bool
    let hideSuperhuman: StoredSetting<Bool>
    let canEditSettings: Bool

    @ObservationIgnored private let data: any MailDataSource
    @ObservationIgnored private let commands: (any MailCommanding)?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(environment: AppEnvironment) {
        data = environment.data
        commands = environment.commands
        canCreate = environment.commands != nil
        hideSuperhuman = StoredSetting(AppSettings.hideSuperhumanLabels, port: environment.settings)
        canEditSettings = SettingsAvailability(environment: environment).canEditSettings
    }

    isolated deinit { task?.cancel() }

    func start() { hideSuperhuman.start() }

    func follow(_ account: AccountID?) {
        task?.cancel()
        labels = []
        guard let account else { return }
        let data = self.data
        task = Task { [weak self] in
            do {
                for try await list in data.labels(account) {
                    guard !Task.isCancelled else { return }
                    self?.labels = list.filter { $0.kind == .user && !$0.isHidden }.sorted {
                        $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
                    }
                }
            } catch {}
        }
    }

    static func cleaned(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func exists(_ name: String) -> Bool {
        let wanted = Self.cleaned(name)
        return labels.contains { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
    }

    /// Returns true when the label was created.
    func create(_ name: String, account: AccountID?) async -> Bool {
        let clean = Self.cleaned(name)
        guard let commands, let account, !clean.isEmpty, !isCreating else { return false }
        guard !exists(clean) else {
            errorMessage = "A label named \(clean) already exists."
            return false
        }
        errorMessage = nil
        isCreating = true
        defer { isCreating = false }
        do {
            _ = try await commands.createLabel(account, name: clean, applyTo: [])
            return true
        } catch {
            errorMessage = (error as? MailPortError)?.description ?? "That label couldn't be created."
            return false
        }
    }
}

struct InboxLabelsSettingsPage: View {
    let phone: PhoneMail
    @State private var model: InboxLabelsModel
    @State private var account: AccountID?
    @State private var newName = ""
    @State private var renaming: LabelInfo?
    @State private var deleting: LabelInfo?
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: InboxLabelsModel(environment: phone.environment))
        _account = State(initialValue: phone.router.active?.id)
    }

    var body: some View {
        List {
            if phone.router.accounts.count > 1 {
                Section {
                    Picker("Account", selection: $account) {
                        ForEach(phone.router.accounts) { state in
                            Text(state.account.displayName ?? state.account.email).tag(Optional(state.id))
                        }
                    }
                } footer: {
                    Text("Each account has its own labels.")
                }
            }
            Section {
                TextField("Label name", text: $newName)
                    .onSubmit(create)
                    .accessibilityIdentifier("settings.labels.name")
                Button("New Label", action: create)
                    .disabled(!model.canCreate || model.isCreating || InboxLabelsModel.cleaned(newName).isEmpty)
            } header: {
                Text("New label")
            } footer: {
                if let error = model.errorMessage { Text(error).foregroundStyle(theme.textDanger) }
            }
            Section {
                if model.labels.isEmpty { InboxFootnote("No labels of your own yet.") }
                ForEach(model.labels) { label in
                    HStack {
                        Text(label.displayName).font(theme.body).foregroundStyle(theme.textPrimary)
                        Spacer(minLength: 0)
                        Text("\(label.totalThreads)").font(theme.date).foregroundStyle(theme.textTertiary)
                    }
                    .accessibilityElement(children: .combine)
                    .contentShape(Rectangle())
                    .contextMenu {
                        if canEdit(label) { LabelEditMenu(label: label, renaming: $renaming, deleting: $deleting) }
                    }
                    .swipeActions(edge: .trailing) {
                        if canEdit(label) {
                            Button(role: .destructive) { deleting = label } label: { Label("Delete", systemImage: "trash") }
                            Button { renaming = label } label: { Label("Rename", systemImage: "pencil") }
                                .tint(theme.accent)
                        }
                    }
                }
            } header: {
                Text("Labels")
            } footer: {
                Text("Swipe a label to rename or delete it. Recolor labels in Gmail.")
            }
            Section {
                Toggle("Hide Superhuman labels",
                       isOn: Binding(get: { model.hideSuperhuman.value },
                                     set: { on in Task { await model.hideSuperhuman.set(on) } }))
                    .disabled(!model.canEditSettings)
            } footer: {
                Text(SuperhumanLabelImportModel.hideNote)
            }
            if let error = model.hideSuperhuman.errorMessage { Section { InboxErrorLine(text: error) } }
        }
        .inboxSettingsPage("Labels", theme: theme)
        .labelEditPrompts(renaming: $renaming, deleting: $deleting, handler: phone.environment.actions.threadActions)
        .task {
            model.start()
            model.follow(account)
        }
        .onChange(of: account) { _, next in model.follow(next) }
    }

    private func canEdit(_ label: LabelInfo) -> Bool {
        label.isUserEditable && phone.environment.actions.threadActions != nil
    }

    private func create() {
        let name = newName
        Task { if await model.create(name, account: account) { newName = "" } }
    }
}
