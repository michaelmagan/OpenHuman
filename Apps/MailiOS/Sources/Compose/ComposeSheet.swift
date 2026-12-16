import MailActions
import MailFeatures
import MailModel
import MailRender
import MailTheme
import OpenHumanCore
import SwiftUI

struct ComposeSheet: View {
    let phone: PhoneMail
    @Bindable var session: ComposeSession
    @State private var formatBar = FormatBarModel()
    @State private var linkDraft: LinkDraft?
    @FocusState private var focus: Field?
    @Environment(\.touch) private var theme

    enum Field: Hashable { case to, cc, bcc, subject }

    struct LinkDraft: Identifiable {
        let id = UUID()
        var text: String
        var hadLink: Bool
    }

    private var isReply: Bool { session.mode == .reply || session.mode == .replyAll }

    /// A new message starts in To; a reply, or a message with its recipients filled in, starts in the body.
    private var startsInBody: Bool { isReply || !session.to.tokens.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            ComposeTopBar(phone: phone, session: session)
            ScrollView {
                VStack(spacing: 0) {
                    ComposeHeader(phone: phone, session: session, focus: $focus, onSubmitSubject: focusBody)
                    ComposeBanners(phone: phone, session: session)
                    editor
                    ComposeFooter(phone: phone, session: session)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            ComposeAssistBar(session: session)
            ComposeActions(phone: phone, session: session)
        }
        .background(theme.card.ignoresSafeArea())
        .presentationBackground(theme.card)
        .presentationDetents([.large])
        .modifier(ComposeAlerts(phone: phone, session: session))
        .alert("Link", isPresented: linkShown, presenting: linkDraft) { draft in
            TextField("https://", text: linkText)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Add") { applyLink(ComposeLink.url(from: linkDraft?.text ?? "")) }
            if draft.hadLink { Button("Remove link", role: .destructive) { applyLink(nil) } }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear {
            formatBar.attach = { phone.presentNested(.attachmentSource(session.id)) }
            ComposeAssist.install(on: formatBar, phone: phone, session: session)
            guard !phone.isRendering, !startsInBody else { return }
            focus = .to
        }
    }

    private var editor: some View {
        ComposerEditorView(session: session, manager: phone.compose, theme: theme.tokens, touch: theme,
                           formatBar: formatBar,
                           placeholder: isReply ? String(localized: "Write your reply") : String(localized: "Write your message"),
                           focusOnAppear: startsInBody && !phone.isRendering, minHeight: 220,
                           onLink: { current in requestLink(current) },
                           onTyped: { string, caret in ComposeAssist.typed(string, caret: caret, session: session) },
                           onEdited: { string, caret in ComposeAssist.edited(string, caret: caret, session: session) })
            .padding(.horizontal, theme.tokens.space5)
    }

    private func focusBody() {
        session.editor?.focusEditor()
    }

    private var coordinator: ComposerEditorView.Coordinator? {
        session.editor as? ComposerEditorView.Coordinator
    }

    private func requestLink(_ current: URL?) {
        linkDraft = LinkDraft(text: coordinator?.suggestedLink(current: current) ?? "", hadLink: current != nil)
    }

    private func applyLink(_ url: URL?) {
        coordinator?.applyLink(url)
        linkDraft = nil
    }

    private var linkShown: Binding<Bool> {
        Binding(get: { linkDraft != nil }, set: { if !$0 { linkDraft = nil } })
    }

    private var linkText: Binding<String> {
        Binding(get: { linkDraft?.text ?? "" }, set: { linkDraft?.text = $0 })
    }
}

/// An address the writer typed into the link dialog.
enum ComposeLink {
    /// http, https and mailto only, like the reader's link rules. A bare "example.com" gets https.
    static func url(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let candidate = text.contains(":") && !text.hasPrefix("localhost") ? text : "https://" + text
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https": return url.host?.isEmpty == false ? url : nil
        case "mailto": return url.absoluteString.count > "mailto:".count ? url : nil
        default: return nil
        }
    }
}

/// The alerts that guard a send: pre-send warnings, the link-recipients check and the send confirmation.
struct ComposeAlerts: ViewModifier {
    let phone: PhoneMail
    @Bindable var session: ComposeSession

    static func line(_ address: EmailAddress) -> String {
        address.name.map { "\($0) <\(address.email)>" } ?? address.email
    }

    func body(content: Content) -> some View {
        content
            .alert(session.preSendWarning?.title ?? "",
                   isPresented: Binding(get: { session.preSendWarning != nil },
                                        set: { if !$0 { session.preSendWarning = nil } }),
                   presenting: session.preSendWarning) { warning in
                Button(PreSendWarning.keepWritingTitle, role: .cancel) { session.cancelPreSendWarning() }
                Button(warning.confirmTitle) { phone.compose.confirmPreSendWarning(warning, in: session) }
            } message: { warning in
                Text(warning.message)
            }
            .alert("Send to these recipients?", isPresented: $session.isLinkConfirmationShown) {
                Button("Edit recipients", role: .cancel) { session.editLinkRecipients() }
                Button(session.linkScheduleDate == nil ? "Send" : "Schedule") {
                    phone.compose.confirmLinkRecipients(in: session)
                }
            } message: {
                Text((session.linkRecipients ?? []).map(Self.line).joined(separator: "\n"))
            }
            .alert(session.sendConfirmation?.title ?? "",
                   isPresented: Binding(get: { session.sendConfirmation != nil },
                                        set: { if !$0 { session.cancelSendConfirmation() } }),
                   presenting: session.sendConfirmation) { card in
                Button("Cancel", role: .cancel) { session.cancelSendConfirmation() }
                Button("Don't ask again") { phone.compose.confirmSend(in: session, stopAsking: true) }
                Button(card.confirmTitle) { phone.compose.confirmSend(in: session) }
            } message: { card in
                Text(card.message)
            }
    }
}
