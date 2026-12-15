import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

/// Split inbox: the tabs of the inbox, their rules and order, with a live match count while editing.
struct InboxSplitsSettingsPage: View {
    let phone: PhoneMail
    @State private var model: SplitSettingsModel
    @State private var confirmDelete: SplitInfo?
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: SplitSettingsModel(environment: phone.environment))
    }

    var body: some View {
        List {
            InboxAccountPicker(accounts: model.accounts, selection: $model.account,
                               footer: "Each account has its own splits.")
            if let note = model.availability.storedItemsNote {
                Section { InboxFootnote(note, tone: .warning) }
            }
            Section {
                ForEach(model.splits) { split in splitRow(split) }
                    .onMove { source, destination in Task { await model.move(from: source, to: destination) } }
                    .moveDisabled(!model.canEdit)
                otherRow
            } header: {
                Text("Splits")
            } footer: {
                Text(SplitSettingsModel.tabOptionsNote)
            }
            Section {
                Button("Add Split") { model.beginAdd() }
                    .disabled(!model.canEdit)
                    .accessibilityIdentifier("settings.splits.add")
                presetMenu
            } footer: {
                if let reason = model.presetsUnavailableReason { Text(reason) }
            }
            eventsSection
            if let error = model.errorMessage {
                Section { InboxErrorLine(text: error) }
            }
        }
        .inboxSettingsPage("Split inbox", theme: theme)
        .toolbar {
            ToolbarItem(placement: .primaryAction) { EditButton().disabled(model.splits.count < 2 || !model.canEdit) }
        }
        .sheet(isPresented: Binding(get: { model.draft != nil }, set: { if !$0 { model.cancelEdit() } })) {
            InboxSplitEditorSheet(model: model)
        }
        .alert("Delete this split?", isPresented: Binding(get: { confirmDelete != nil },
                                                          set: { if !$0 { confirmDelete = nil } })) {
            Button("Cancel", role: .cancel) { confirmDelete = nil }
            Button("Delete", role: .destructive) {
                if let split = confirmDelete { Task { await model.delete(split) } }
                confirmDelete = nil
            }
        } message: {
            Text("Its conversations move to the next tab that matches, or to Other. Nothing changes in Gmail.")
        }
        .task { model.start() }
    }

    private func splitRow(_ split: SplitInfo) -> some View {
        Button { model.beginEdit(split) } label: {
            VStack(alignment: .leading, spacing: theme.tokens.space1) {
                HStack {
                    Text(split.name).font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
                    Spacer(minLength: 0)
                    if split.unreadThreads > 0 {
                        Text(SplitSettingsModel.unreadTitle(split.unreadThreads))
                            .font(theme.date).foregroundStyle(theme.textTertiary)
                    }
                }
                Text(SplitSettingsModel.ruleSummary(split.ruleText, limit: 60))
                    .font(theme.snippet.monospaced())
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                if let flags = flags(for: split) {
                    Text(flags).font(theme.date).foregroundStyle(theme.textTertiary)
                }
            }
        }
        .disabled(!model.canEdit)
        .swipeActions(edge: .trailing) {
            Button("Delete", role: .destructive) { confirmDelete = split }
                .disabled(!model.canEdit)
        }
        .contextMenu {
            Button("Edit", systemImage: "pencil") { model.beginEdit(split) }
            Toggle("Hide when empty", isOn: Binding(get: { model.isHiddenWhenEmpty(split) },
                                                    set: { hidden in Task { await model.setHiddenWhenEmpty(split, hidden) } }))
                .disabled(!model.canHideWhenEmpty)
            Toggle("Also show in Important/Other",
                   isOn: Binding(get: { model.isAlsoShownInInbox(split) },
                                 set: { on in Task { await model.setAlsoShownInInbox(split, on) } }))
                .disabled(!model.canSetAlsoShow)
            Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = split }
        }
        .accessibilityLabel("\(split.name), \(split.ruleText)")
    }

    private func flags(for split: SplitInfo) -> String? {
        var parts: [String] = []
        if model.isHiddenWhenEmpty(split) { parts.append("Hidden when empty") }
        if model.isAlsoShownInInbox(split) { parts.append("Also in Important/Other") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var otherRow: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space1) {
            HStack {
                Label("Other", systemImage: "lock").font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
                Spacer(minLength: 0)
                if model.otherTotal != nil, let unread = model.otherUnread, unread > 0 {
                    Text(SplitSettingsModel.unreadTitle(unread)).font(theme.date).foregroundStyle(theme.textTertiary)
                }
            }
            Text(SplitSettingsModel.otherNote).font(theme.snippet).foregroundStyle(theme.textSecondary)
            Toggle("Hide when empty", isOn: Binding(get: { model.isOtherHiddenWhenEmpty },
                                                    set: { hidden in Task { await model.setOtherHiddenWhenEmpty(hidden) } }))
                .font(theme.snippet)
                .disabled(!model.canHideWhenEmpty)
        }
        .moveDisabled(true)
        .deleteDisabled(true)
    }

    private var presetMenu: some View {
        Menu("Add Preset") {
            ForEach(model.presets) { preset in
                Button {
                    model.beginPreset(preset)
                } label: {
                    Text(model.existingSplit(for: preset) == nil ? preset.name : "\(preset.name) (already added)")
                    Text(preset.summary)
                }
            }
        }
        .disabled(!model.canEdit)
    }

    @ViewBuilder private var eventsSection: some View {
        if model.eventsOffer != nil || model.eventsChange != nil || model.canRescanEvents {
            Section("Events") {
                if let offer = model.eventsOffer {
                    InboxFootnote(offer.explanation)
                    Button(offer.buttonTitle) { Task { await model.acceptEventsOffer() } }
                }
                if model.eventsChange != nil {
                    Button("Undo") { Task { await model.undoEventsChange() } }
                }
                Button("Re-scan for Invites") { Task { await model.rescanEvents() } }
                    .disabled(!model.canRescanEvents)
                if let note = model.eventsNote { InboxFootnote(note) }
            }
        }
    }
}

/// Create or edit one split: a name, a rule and a live count of the conversations the rule matches.
struct InboxSplitEditorSheet: View {
    let model: SplitSettingsModel
    @Environment(\.touch) private var theme
    @FocusState private var focused: Field?

    private enum Field { case name, rule }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: Binding(get: { model.draft?.name ?? "" }, set: { model.draft?.name = $0 }))
                        .focused($focused, equals: .name)
                        .accessibilityIdentifier("settings.splits.name")
                } footer: {
                    if let preview = model.preview { Text(preview).accessibilityIdentifier("settings.splits.matchCount") }
                }
                Section {
                    TextField("Rule", text: Binding(get: { model.draft?.ruleText ?? "" },
                                                    set: { model.draft?.ruleText = $0; model.updatePreview() }),
                              prompt: Text(verbatim: "from:(@acme.example) OR label:Clients"), axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused, equals: .rule)
                        .accessibilityIdentifier("settings.splits.rule")
                } header: {
                    Text("Rule")
                } footer: {
                    Text("Uses the same search words as the search bar.")
                }
                if let error = model.errorMessage { Section { InboxErrorLine(text: error) } }
            }
            .scrollContentBackground(.hidden)
            .background(theme.window)
            .navigationTitle(model.draft?.id == nil ? "New split" : "Edit split")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancelEdit() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await model.save() } }.disabled(!model.canSave)
                }
            }
            .onAppear { focused = (model.draft?.name.isEmpty ?? true) ? .name : nil }
        }
        .presentationDetents([.medium, .large])
    }
}
