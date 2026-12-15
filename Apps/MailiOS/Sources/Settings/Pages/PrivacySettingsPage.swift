import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

struct PrivacySettingsPage: View {
    let phone: PhoneMail
    @State private var model: PrivacySettingsModel
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _model = State(initialValue: PrivacySettingsModel(environment: phone.environment))
    }

    var body: some View {
        Form {
            if model.accounts.count > 1 {
                Section {
                    Picker("Account", selection: $model.account) {
                        ForEach(model.accounts) { Text($0.alias ?? $0.email).tag(Optional($0.id)) }
                    }
                } footer: {
                    Text("Remote images are set for each account.")
                }
            }
            if let policy = model.policy, let senders = model.senders {
                Section {
                    Picker("Remote images", selection: Binding(get: { policy.value },
                                                               set: { value in Task { await model.setPolicy(value) } })) {
                        ForEach(RemoteImagePolicy.allCases, id: \.self) { Text(PrivacySettingsModel.title($0)).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .accessibilityLabel("Remote images")
                } header: {
                    Text("Remote images")
                } footer: {
                    Text(PrivacySettingsModel.blockNote)
                }
                .disabled(!model.availability.canEditSettings)
                Section {
                    ForEach(senders.value, id: \.self) { sender in
                        Text(sender)
                            .swipeActions {
                                Button("Remove", role: .destructive) { Task { await model.removeSender(sender) } }
                            }
                    }
                    HStack {
                        TextField("name@example.com or @example.com", text: $model.newSender)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.emailAddress)
                            .submitLabel(.done)
                            .onSubmit { Task { await model.addSender() } }
                        Button("Add") { Task { await model.addSender() } }
                            .disabled(model.newSender.isEmpty)
                    }
                } header: {
                    Text("Always load images from")
                } footer: {
                    Text(RemoteContentPolicy.unverifiedSenderNote)
                }
                .disabled(!model.availability.canEditSettings)
                if let message = model.errorMessage {
                    Section { Text(message).foregroundStyle(theme.textDanger) }
                }
            } else {
                Section { Text("Sign in to choose how remote images load.").foregroundStyle(theme.textSecondary) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.window)
        .navigationTitle("Privacy")
        .navigationBarTitleDisplayMode(.inline)
        .task { model.start() }
    }
}
