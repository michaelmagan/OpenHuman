import MailFeatures
import MailModel
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PhoneSignInView: View {
    @Bindable var model: SignInModel
    @State private var importing = false
    @FocusState private var pasteFocused: Bool
    @Environment(\.touch) private var theme

    static let readySentence = "Sign in to use your Gmail on this iPhone."
    static let needsClientSentence = "Import your Google client file once to use Gmail here."
    static let waitingSentence = "Finish on Google's page."
    static let keychainNote = "Your sign-in is kept in this iPhone's Keychain."
    static let remoteSteps = "Open this address on a computer or another device and sign in. The page it ends on "
        + "doesn't load; copy that page's address and paste it here."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.tokens.space5) {
                header
                if model.phase == .remotePreparing || model.phase == .remotePaste || model.phase == .remoteCompleting {
                    remoteStep
                } else {
                    mainStep
                }
                messages
            }
            .padding(.horizontal, theme.tokens.space8)
            .padding(.top, 96)
            .padding(.bottom, theme.tokens.space8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(theme.window.ignoresSafeArea())
        .task {
            if model.pasteboard == nil { model.pasteboard = PhonePasteboard() }
            await model.run()
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                model.importFailed()
                return
            }
            Task { await model.importClient(json: data) }
        }
        .onChange(of: model.phase) { _, phase in pasteFocused = phase == .remotePaste }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space4) {
            Image(systemName: "envelope")
                .font(.system(.largeTitle, weight: .semibold))
                .foregroundStyle(theme.onAccent)
                .frame(width: 64, height: 64)
                .background(RoundedRectangle(cornerRadius: theme.tokens.radiusLG).fill(theme.accent))
                .accessibilityHidden(true)
            Text(SignInModel.appName)
                .font(theme.title)
                .foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(sentence)
                .font(theme.body)
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sentence: String {
        switch model.phase {
        case .checking: return Self.readySentence
        case .needsClient: return Self.needsClientSentence
        case .ready:
            if model.clientLacksSecret { return SignInModel.importFullFileSentence }
            return model.notice ?? Self.readySentence
        case .signingIn:
            if let email = model.usingSharedSignIn { return "Signing in as \(email)…" }
            return Self.waitingSentence
        case .remotePreparing, .remotePaste, .remoteCompleting: return SignInModel.remoteSentence
        case .signedIn: return SignInModel.signedInSentence
        }
    }

    @ViewBuilder
    private var mainStep: some View {
        switch model.phase {
        case .checking, .signedIn:
            ProgressView()
                .frame(maxWidth: .infinity, alignment: .leading)
        case .needsClient:
            if model.canImportClient {
                primaryButton("Import Client File…", identifier: "signin.importClient") { importing = true }
            }
            hint(model.clientFixHint)
        case .ready:
            readyStep
        case .signingIn:
            HStack(spacing: theme.tokens.space3) {
                ProgressView()
                if model.usingSharedSignIn == nil {
                    Button("Cancel") { model.cancel() }
                        .font(theme.bodyStrong)
                        .accessibilityIdentifier("signin.cancel")
                }
            }
        case .remotePreparing, .remotePaste, .remoteCompleting:
            EmptyView()
        }
    }

    @ViewBuilder
    private var readyStep: some View {
        if let warning = model.clientWarning {
            Text(warning)
                .font(theme.snippet)
                .foregroundStyle(theme.textWarning)
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.canImportClient {
            primaryButton("Import Client File…", identifier: "signin.importClient") { importing = true }
            hint(model.clientFixHint)
        }
        if model.canSignIn {
            ForEach(model.sharedSignIns, id: \.self) { email in
                primaryButton("Continue as \(email)", identifier: "signin.shared") { model.useSharedSignIn(email) }
            }
            if model.showsAccountField {
                TextField("Google account (optional)", text: $model.loginHint)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(theme.body)
                    .padding(theme.tokens.space3)
                    .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD).fill(theme.sunken))
                    .accessibilityIdentifier("signin.account")
            }
            if model.sharedSignIns.isEmpty {
                primaryButton("Sign in with Google", identifier: "signin.google") { model.signIn() }
            } else {
                secondaryButton("Sign in with another account") { model.signIn() }
            }
            Text(Self.keychainNote)
                .font(theme.date)
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: theme.tokens.space1) {
                if !model.showsAccountField {
                    secondaryButton("Use a specific account") { model.useSpecificAccount() }
                }
                if model.canSignInFromAnotherDevice {
                    secondaryButton("Sign in from another device") { model.beginRemote() }
                        .accessibilityIdentifier("signin.remote")
                }
                if model.canImportAnotherClient {
                    secondaryButton("Import a different client file…") { importing = true }
                }
            }
        }
    }

    @ViewBuilder
    private var remoteStep: some View {
        switch model.phase {
        case .remotePreparing:
            ProgressView()
                .frame(maxWidth: .infinity, alignment: .leading)
        case .remotePaste:
            hint(Self.remoteSteps)
            if let url = model.remoteURL {
                Text(url.absoluteString)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(4)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .padding(theme.tokens.space3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD).fill(theme.sunken))
                HStack(spacing: theme.tokens.space4) {
                    Button(model.remoteAddressCopied ? "Copied" : "Copy Address") { model.copyRemoteAddress() }
                        .font(theme.bodyStrong)
                    SwiftUI.ShareLink(item: url) { Text("Share") }
                        .font(theme.bodyStrong)
                }
            }
            TextField("Paste the address here", text: $model.pastedAddress, axis: .vertical)
                .lineLimit(1...4)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.footnote, design: .monospaced))
                .padding(theme.tokens.space3)
                .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD).fill(theme.sunken))
                .focused($pasteFocused)
                .onSubmit { model.submitPasted() }
                .accessibilityIdentifier("signin.paste")
            HStack(spacing: theme.tokens.space4) {
                primaryButton("Continue", identifier: "signin.remoteContinue") { model.submitPasted() }
                Button("Cancel") { model.cancelRemote() }
                    .font(theme.bodyStrong)
            }
        case .remoteCompleting:
            HStack(spacing: theme.tokens.space3) {
                ProgressView()
                Text("Finishing sign-in…")
                    .font(theme.snippet)
                    .foregroundStyle(theme.textSecondary)
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var messages: some View {
        if let note = model.clientNote, model.errorMessage == nil {
            hint(note)
        }
        if let error = model.errorMessage {
            Text(error)
                .font(theme.snippet)
                .foregroundStyle(theme.textDanger)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("signin.error")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(theme.snippet)
            .foregroundStyle(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func primaryButton(_ title: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(theme.bodyStrong)
                .lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier(identifier)
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(theme.subject)
            .foregroundStyle(theme.textLink)
            .frame(minHeight: 44)
    }
}

@MainActor
final class PhonePasteboard: TextPasteboard {
    func copy(_ text: String) { UIPasteboard.general.string = text }
}
