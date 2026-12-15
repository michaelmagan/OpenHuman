import MailFeatures
import MailTheme
import MailUI
import SwiftUI
import UniformTypeIdentifiers

struct SettingsSheet: View {
    let phone: PhoneMail
    @State private var accounts: AccountsSettingsModel
    @State private var importing = false
    @Environment(ThemeStore.self) private var themes
    @Environment(\.touch) private var theme

    init(phone: PhoneMail) {
        self.phone = phone
        _accounts = State(initialValue: AccountsSettingsModel(environment: phone.environment))
    }

    static let signOutTitle = "Sign out of this account?"
    static let signOutMessage = "Mail removes this account from this iPhone: its downloaded mail, drafts not yet sent "
        + "and the sign-in kept in this iPhone's Keychain. Nothing changes in Gmail. To get the mail back, sign in again."
    static let signOutButton = "Sign Out of This iPhone"
    static let accountsFooter = "Signing out removes the account and its mail from this iPhone only. Nothing changes "
        + "in Gmail."

    var body: some View {
        NavigationStack {
            Form {
                if phone.environment.isFake {
                    Section("Accounts") {
                        ForEach(phone.router.accounts) { state in
                            LabeledContent(state.account.displayName ?? "Account", value: state.account.email)
                        }
                        Label("Sample mail on this iPhone. Nothing reaches Google.", systemImage: "info.circle")
                            .font(theme.snippet)
                            .foregroundStyle(theme.textSecondary)
                    }
                } else {
                    liveAccounts
                }
                Section("Appearance") {
                    Picker("Theme", selection: appearance) {
                        Text("System").tag(AppearanceMode.system)
                        Text("Light").tag(AppearanceMode.light)
                        Text("Dark").tag(AppearanceMode.dark)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.appearance")
                }
                Section {
                    LabeledContent("Version", value: Self.version)
                    LabeledContent("Build", value: BuildFlavor.name)
                } footer: {
                    Text("More settings come to iPhone in later updates.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(theme.window)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { phone.showsSettings = false }
                }
            }
            .confirmationDialog(Self.signOutTitle, isPresented: removalShown, titleVisibility: .visible) {
                Button(Self.signOutButton, role: .destructive) { accounts.confirmRemoval() }
                if accounts.removalOffersSharedSignIn {
                    Button(AccountsSettingsModel.removalSharedSignInButton, role: .destructive) {
                        accounts.confirmRemoval(includingSharedSignIn: true)
                    }
                }
                Button("Cancel", role: .cancel) { accounts.cancelRemoval() }
            } message: {
                Text(accounts.removalOffersSharedSignIn
                     ? Self.signOutMessage + " " + AccountsSettingsModel.removalSharedSignInNote : Self.signOutMessage)
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    accounts.importFailed()
                    return
                }
                Task { await accounts.importClient(json: data) }
            }
            .task {
                guard !phone.environment.isFake else { return }
                accounts.start()
            }
        }
    }

    private var liveAccounts: some View {
        Section {
            ForEach(accounts.rows) { row in
                HStack(spacing: theme.tokens.space3) {
                    VStack(alignment: .leading, spacing: theme.tokens.space1) {
                        Text(row.name.isEmpty ? row.email : row.name)
                            .font(theme.body)
                            .foregroundStyle(theme.textPrimary)
                        if !row.name.isEmpty {
                            Text(row.email)
                                .font(theme.snippet)
                                .foregroundStyle(theme.textSecondary)
                        }
                        Text(row.status)
                            .font(theme.date)
                            .foregroundStyle(row.needsSignIn ? theme.textDanger : theme.textTertiary)
                    }
                    Spacer(minLength: 0)
                    Menu {
                        Button("Sign In Again", systemImage: "arrow.clockwise") {
                            Task { await accounts.reauthorize(row.id) }
                        }
                        Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                            Task { await accounts.askToRemove(row.id) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(theme.smallIcon)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("Options for \(row.email)")
                }
                .swipeActions {
                    Button("Sign Out", role: .destructive) { Task { await accounts.askToRemove(row.id) } }
                }
            }
            if accounts.rows.contains(where: \.needsSignIn) {
                Label("Google signed an account out. Sign in again from its menu.", systemImage: "exclamationmark.triangle")
                    .font(theme.snippet)
                    .foregroundStyle(theme.textDanger)
            }
            Button(accounts.isAdding ? "Signing In…" : "Add Account") { Task { await accounts.addAccount() } }
                .disabled(!accounts.canAddAccount)
                .accessibilityIdentifier("settings.addAccount")
            Button("Import Google Client File…") { importing = true }
                .disabled(!accounts.canChangeClients)
            if let notice = accounts.clientNotice {
                Text(notice)
                    .font(theme.snippet)
                    .foregroundStyle(theme.textSecondary)
            }
            if let error = accounts.errorMessage {
                Text(error)
                    .font(theme.snippet)
                    .foregroundStyle(theme.textDanger)
            }
        } header: {
            Text("Accounts")
        } footer: {
            Text(Self.accountsFooter)
        }
    }

    private var removalShown: Binding<Bool> {
        Binding(get: { accounts.confirmingRemoval != nil }, set: { if !$0 { accounts.cancelRemoval() } })
    }

    private var appearance: Binding<AppearanceMode> {
        Binding(get: { themes.preferences.mode }, set: { mode in
            var next = themes.preferences
            next.mode = mode
            themes.preferences = next
        })
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }
}
