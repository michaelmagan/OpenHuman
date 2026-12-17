import MailFeatures
import MailTheme
import OpenHumanCloudSyncAdapters
import SwiftUI

/// Settings > iCloud: status, Sync now, the on/off switch, and deleting the iCloud copy under Advanced
struct ICloudSettingsPage: View {
    let phone: PhoneMail
    @State private var model: ICloudSettingsModel
    @State private var showsAdvanced = false
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: ICloudSettingsModel(source: CloudSyncFeature.status))
    }

    var body: some View {
        Form {
            Section {
                Toggle(ICloudSettingsModel.toggleTitle,
                       isOn: Binding(get: { model.isOn }, set: { on in Task { await model.setOn(on) } }))
                    .disabled(!model.canToggle)
                    .accessibilityHint(ICloudSettingsModel.toggleHelp)
                    .accessibilityIdentifier("settings.icloud.toggle")
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    statusRow(model.status(at: context.date))
                }
                if model.canResume {
                    Button(ICloudSettingsModel.resumeTitle) { Task { await model.resume() } }
                        .accessibilityHint(ICloudSettingsModel.resumeHelp)
                        .accessibilityIdentifier("settings.icloud.resume")
                } else if model.isInBuild {
                    Button(ICloudSettingsModel.syncNowTitle) { Task { await model.syncNow() } }
                        .disabled(!model.canSyncNow)
                        .accessibilityHint("Syncs with iCloud now")
                        .accessibilityIdentifier("settings.icloud.syncNow")
                }
                if let count = model.parkedCount {
                    LabeledContent {
                        Text(count, format: .number).monospacedDigit()
                    } label: {
                        HStack(spacing: 6) {
                            Text(ICloudSettingsModel.parkedTitle)
                            ICloudInfoButton(title: ICloudSettingsModel.parkedTitle, text: ICloudSettingsModel.parkedHelp)
                        }
                    }
                    .accessibilityIdentifier("settings.icloud.parked")
                }
            } footer: {
                Text(ICloudSettingsModel.syncsHelp)
            }
            if let error = model.visibleActionError {
                Section { Text(error).foregroundStyle(theme.textDanger) }
            }
            if model.isInBuild {
                Section {
                    DisclosureGroup(ICloudSettingsModel.advancedTitle, isExpanded: $showsAdvanced) {
                        Button(ICloudSettingsModel.deleteTitle, role: .destructive) { model.requestDelete() }
                            .disabled(!model.canDelete)
                            .accessibilityHint(ICloudSettingsModel.deleteHelp)
                            .accessibilityIdentifier("settings.icloud.delete")
                    }
                    .accessibilityIdentifier("settings.icloud.advanced")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle(ICloudSettingsModel.pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(ICloudSettingsModel.deleteConfirmTitle, isPresented: $model.confirmingDelete,
                            titleVisibility: .visible) {
            Button(ICloudSettingsModel.deleteConfirmAction, role: .destructive) { Task { await model.confirmDelete() } }
            Button("Cancel", role: .cancel) { model.cancelDelete() }
        } message: {
            Text(ICloudSettingsModel.deleteConfirmMessage)
        }
    }

    private func statusRow(_ line: ICloudStatusLine) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(line.text)
                .foregroundStyle(line.detail == nil ? color(line.tone) : theme.textPrimary)
            if let detail = line.detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(color(line.tone))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.icloud.status")
    }

    private func color(_ tone: ICloudStatusTone) -> Color {
        switch tone {
        case .secondary: theme.textSecondary
        case .warning: theme.textWarning
        case .danger: theme.textDanger
        }
    }
}

/// An info symbol that shows a short explanation in a popover, as a tooltip would on the Mac
private struct ICloudInfoButton: View {
    let title: String
    let text: String
    @State private var shown = false
    @Environment(\.touch) private var theme

    var body: some View {
        Button {
            shown = true
        } label: {
            Image(systemName: "info.circle").foregroundStyle(theme.textSecondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("About \(title)")
        .popover(isPresented: $shown) {
            Text(text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
                .padding()
                .frame(idealWidth: 280)
                .presentationCompactAdaptation(.popover)
        }
    }
}
