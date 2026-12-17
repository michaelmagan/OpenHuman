import MailFeatures
import MailTheme
import SwiftUI

/// Settings > iCloud: status, Sync now, the on/off switch, and deleting the iCloud copy under Advanced
struct ICloudSettingsPane: View {
    @State private var model: ICloudSettingsModel
    @State private var showsAdvanced = false

    init(source: (any ICloudSyncSource)?) {
        self.init(model: ICloudSettingsModel(source: source))
    }

    init(model: ICloudSettingsModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        SettingsPageScaffold(title: ICloudSettingsModel.pageTitle) {
            SettingsSection {
                SettingsRow(ICloudSettingsModel.toggleTitle,
                            isOn: Binding(get: { model.isOn }, set: { on in Task { await model.setOn(on) } }))
                    .disabled(!model.canToggle)
                    .help(ICloudSettingsModel.syncsHelp + " " + ICloudSettingsModel.toggleHelp)
                    .accessibilityIdentifier("settings.icloud.toggle")
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    statusRow(model.status(at: context.date))
                }
                if let count = model.parkedCount {
                    SettingsRow(ICloudSettingsModel.parkedTitle) {
                        Text(count, format: .number)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .help(ICloudSettingsModel.parkedHelp)
                    .accessibilityIdentifier("settings.icloud.parked")
                }
            }
            SettingsErrorLine(text: model.visibleActionError)
            if model.isInBuild {
                SettingsSection {
                    DisclosureGroup(ICloudSettingsModel.advancedTitle, isExpanded: $showsAdvanced) {
                        SettingsRow(ICloudSettingsModel.deleteTitle) {
                            Button(ICloudSettingsModel.deleteTitle + "…", role: .destructive) { model.requestDelete() }
                                .disabled(!model.canDelete)
                                .accessibilityLabel(ICloudSettingsModel.deleteTitle)
                                .accessibilityHint(ICloudSettingsModel.deleteHelp)
                                .accessibilityIdentifier("settings.icloud.delete")
                        }
                        .help(ICloudSettingsModel.deleteHelp)
                    }
                    .accessibilityIdentifier("settings.icloud.advanced")
                }
                .confirmationDialog(ICloudSettingsModel.deleteConfirmTitle, isPresented: $model.confirmingDelete) {
                    Button(ICloudSettingsModel.deleteConfirmAction, role: .destructive) {
                        Task { await model.confirmDelete() }
                    }
                    Button("Cancel", role: .cancel) { model.cancelDelete() }
                } message: {
                    Text(ICloudSettingsModel.deleteConfirmMessage)
                }
            }
        }
    }

    private func statusRow(_ line: ICloudStatusLine) -> some View {
        SettingsRow(line.text, status: line.detail, statusTone: Self.tone(line)) {
            if model.canResume {
                Button(ICloudSettingsModel.resumeTitle) { Task { await model.resume() } }
                    .help(ICloudSettingsModel.resumeHelp)
                    .accessibilityHint(ICloudSettingsModel.resumeHelp)
                    .accessibilityIdentifier("settings.icloud.resume")
            } else if model.isInBuild {
                Button(ICloudSettingsModel.syncNowTitle) { Task { await model.syncNow() } }
                    .disabled(!model.canSyncNow)
                    .accessibilityHint("Syncs with iCloud now")
                    .accessibilityIdentifier("settings.icloud.syncNow")
            }
        }
        .accessibilityIdentifier("settings.icloud.status")
    }

    static func tone(_ line: ICloudStatusLine) -> SettingsTone {
        switch line.tone {
        case .secondary: .secondary
        case .warning: .warning
        case .danger: .danger
        }
    }
}
