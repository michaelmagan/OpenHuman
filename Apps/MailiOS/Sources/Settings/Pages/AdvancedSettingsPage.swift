import MailFeatures
import MailTheme
import MailUI
import SwiftUI
import UniformTypeIdentifiers

struct AdvancedSettingsPage: View {
    let phone: PhoneMail
    @State private var features: FeaturesSettingsModel
    @State private var transfer: SettingsTransferModel
    @State private var settingsFile: AdvancedExportFile?
    @State private var diagnosticsFile: AdvancedExportFile?
    @State private var importing = false
    @State private var note: String?
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _features = State(initialValue: FeaturesSettingsModel(environment: phone.environment))
        _transfer = State(initialValue: SettingsTransferModel(environment: phone.environment))
    }

    private var rows: [FeaturesSettingsModel.Row] { PhoneSettingsVisibility.featureRows(features.rows) }
    private var preferences: SystemPreferences { phone.environment.system.preferences }

    var body: some View {
        Form {
            if !rows.isEmpty {
                Section {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle(row.title, isOn: Binding(get: { row.isOn }, set: { features.set(row.id, enabled: $0) }))
                            Text(row.detail).font(.footnote).foregroundStyle(theme.textSecondary)
                            if row.needsRestart {
                                Text("Restart Mail to apply.").font(.footnote).foregroundStyle(theme.textWarning)
                            }
                        }
                    }
                } header: {
                    Text("Features")
                } footer: {
                    Text("Each switch adds or removes a feature the next time Mail starts.")
                }
            }
            if features.rows.contains(where: { $0.id == .unsubscribe }) {
                Section {
                    Toggle("Offer cleanup after unsubscribing", isOn: Binding(
                        get: { preferences.unsubscribeCleanupOffer }, set: { preferences.unsubscribeCleanupOffer = $0 }))
                } footer: {
                    Text("After an unsubscribe is sent, offers to archive or trash the other mail from that sender on "
                        + "this iPhone. One undo brings it all back.")
                }
            }
            Section {
                Button("Export settings") { Task { await exportSettings() } }
                    .fileExporter(isPresented: shown($settingsFile), document: settingsFile, contentType: .json,
                                  defaultFilename: "Mail settings") { result in
                        if case .failure = result { note = "The file couldn't be saved." } else { note = "Settings exported." }
                    }
                Button("Import settings") { importing = true }
                    .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                        guard case .success(let url) = result else { return }
                        Task { await prepareImport(url) }
                    }
                if let preview = transfer.preview { previewRows(preview) }
            } header: {
                Text("Settings file")
            } footer: {
                Text(note ?? "One file with your splits, snippets and settings. It holds no mail and no sign-in. "
                    + "Importing adds or replaces by name and never deletes.")
            }
            if phone.environment.modules.modules.contains(.diagnostics) {
                Section {
                    Button("Export diagnostics") { Task { await exportDiagnostics() } }
                        .fileExporter(isPresented: shown($diagnosticsFile), document: diagnosticsFile, contentType: .zip,
                                      defaultFilename: diagnosticsFile?.suggestedName ?? "Mail diagnostics") { _ in }
                } header: {
                    Text("Diagnostics")
                } footer: {
                    Text("Contains no email content: no subjects, addresses or message text.")
                }
            }
            Section("About") {
                LabeledContent("Version", value: SettingsPage.version)
                LabeledContent("Build", value: BuildFlavor.name)
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func previewRows(_ preview: SettingsImportPreview) -> some View {
        Text("This file would add \(preview.splitsToAdd) splits and \(preview.snippetsToAdd) snippets, replace "
            + "\(preview.splitsToReplace) splits and \(preview.snippetsToReplace) snippets with the same name, and set "
            + "\(preview.settingsToApply) settings.")
        if preview.accountsSkipped > 0 {
            Text("\(preview.accountsSkipped) account(s) in the file aren't signed in here and are skipped.")
                .font(.footnote).foregroundStyle(theme.textSecondary)
        }
        if preview.settingsSkipped > 0 {
            Text("\(preview.settingsSkipped) setting(s) in the file have values Mail doesn't accept and are skipped.")
                .font(.footnote).foregroundStyle(theme.textSecondary)
        }
        if let stored = preview.storedItemsNote {
            Text(stored + " Splits and snippets are skipped.").font(.footnote).foregroundStyle(theme.textSecondary)
        }
        Button("Import") { Task { note = await transfer.applyImport() } }
            .disabled(preview.isEmpty)
        Button("Cancel", role: .cancel) { transfer.cancelImport() }
    }

    private func shown(_ file: Binding<AdvancedExportFile?>) -> Binding<Bool> {
        Binding(get: { file.wrappedValue != nil }, set: { if !$0 { file.wrappedValue = nil } })
    }

    private func exportSettings() async {
        do { settingsFile = AdvancedExportFile(data: try await transfer.export(), suggestedName: "Mail settings") }
        catch { note = "The settings couldn't be read." }
    }

    private func exportDiagnostics() async {
        let system = phone.environment.system
        system.startDiagnostics()
        guard let exporter = system.diagnostics else {
            note = "Diagnostics aren't available."
            return
        }
        do {
            let name = exporter.suggestedFileName()
            diagnosticsFile = AdvancedExportFile(data: try await exporter.build(),
                                                 suggestedName: name.hasSuffix(".zip") ? String(name.dropLast(4)) : name)
        } catch {
            note = "The diagnostics couldn't be exported."
        }
    }

    private func prepareImport(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            note = "That file couldn't be read."
            return
        }
        do {
            _ = try await transfer.prepareImport(data)
            note = nil
        } catch {
            note = (error as? SettingsTransferError)?.description ?? "That file couldn't be read."
        }
    }
}

/// Bytes handed to the system file exporter; the content type comes from the exporter call.
struct AdvancedExportFile: FileDocument {
    static let readableContentTypes: [UTType] = [.json, .zip]
    static let writableContentTypes: [UTType] = [.json, .zip]
    var data: Data
    var suggestedName: String

    init(data: Data, suggestedName: String) {
        self.data = data
        self.suggestedName = suggestedName
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        suggestedName = ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
