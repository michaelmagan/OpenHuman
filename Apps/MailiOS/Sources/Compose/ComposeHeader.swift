import MailFeatures
import MailModel
import SwiftUI

struct ComposeTopBar: View {
    let phone: PhoneMail
    let session: ComposeSession
    @Environment(\.touch) private var theme

    var body: some View {
        HStack(spacing: theme.tokens.space3) {
            AvatarView(name: session.from.name, email: session.from.email, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.from.email)
                    .font(theme.bodyStrong)
                    .foregroundStyle(theme.textPrimary)
                Text(session.title)
                    .font(theme.snippet)
                    .foregroundStyle(theme.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if let state = session.saveState.text {
                Text(state)
                    .font(theme.caption)
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
                    .accessibilityIdentifier("compose.saveState")
            }
            CircleIconButton(systemImage: "xmark", label: "Close and keep the draft", size: 44) {
                phone.closeComposer(session)
            }
            .accessibilityIdentifier("compose.close")
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.vertical, theme.tokens.space3)
    }
}

/// From, To, Cc, Bcc and Subject. Cc and Bcc open from To, and stay open once they hold an address.
struct ComposeHeader: View {
    let phone: PhoneMail
    @Bindable var session: ComposeSession
    var focus: FocusState<ComposeSheet.Field?>.Binding
    let onSubmitSubject: () -> Void
    @Environment(\.touch) private var theme

    private var isReply: Bool { session.mode == .reply || session.mode == .replyAll }
    private var showsCc: Bool { session.showsCc || !session.cc.tokens.isEmpty }
    private var showsBcc: Bool { session.showsBcc || !session.bcc.tokens.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            divider
            if session.offersFromPicker { fromRow }
            RecipientRow(field: session.to, focus: focus, focusValue: .to) { reveal }
            if showsCc {
                divider
                RecipientRow(field: session.cc, focus: focus, focusValue: .cc)
            }
            if showsBcc {
                divider
                RecipientRow(field: session.bcc, focus: focus, focusValue: .bcc)
            }
            if session.showsSubject || !isReply {
                divider
                subject
            }
            divider
        }
    }

    /// Cc and Bcc buttons at the end of the To row, until both are open.
    @ViewBuilder private var reveal: some View {
        if !showsCc || !showsBcc {
            HStack(spacing: 0) {
                if !showsCc {
                    revealButton("Cc", id: "compose.showCc") {
                        session.showCc()
                        focus.wrappedValue = .cc
                    }
                }
                if !showsBcc {
                    revealButton("Bcc", id: "compose.showBcc") {
                        session.showBcc()
                        focus.wrappedValue = .bcc
                    }
                }
            }
        }
    }

    private func revealButton(_ title: LocalizedStringKey, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(theme.subject)
                .foregroundStyle(theme.accent)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var fromRow: some View {
        VStack(spacing: 0) {
            Button { phone.presentNested(.fromPicker(session.id)) } label: {
                HStack(spacing: theme.tokens.space3) {
                    Text("From")
                        .font(theme.subject)
                        .foregroundStyle(theme.textTertiary)
                    Text(session.from.display)
                        .font(theme.subject)
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(theme.caption)
                        .foregroundStyle(theme.textTertiary)
                }
                .padding(.horizontal, theme.tokens.space5)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("From \(session.from.display)")
            .accessibilityHint("Choose the address to send from")
            .accessibilityIdentifier("compose.from")
            if session.showsFromReason, let reason = FromReasonText.text(for: session) {
                Text(reason)
                    .font(theme.caption)
                    .foregroundStyle(session.from.needsVerification ? theme.textWarning : theme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, theme.tokens.space5)
                    .padding(.bottom, theme.tokens.space2)
            }
            divider
        }
    }

    private var subject: some View {
        HStack(spacing: theme.tokens.space3) {
            Text("Subject")
                .font(theme.subject)
                .foregroundStyle(theme.textTertiary)
            TextField("", text: $session.subject)
                .font(theme.subject)
                .foregroundStyle(theme.textPrimary)
                .focused(focus, equals: .subject)
                .submitLabel(.next)
                .onSubmit(onSubmitSubject)
                .accessibilityLabel("Subject")
                .accessibilityIdentifier("compose.subject")
        }
        .padding(.horizontal, theme.tokens.space5)
        .frame(minHeight: 50)
    }

    private var divider: some View {
        Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
    }
}

enum FromReasonText {
    /// Why the From address is not the usual one, in a few words.
    @MainActor static func text(for session: ComposeSession) -> String? {
        var parts = [session.fromReason.text]
        if session.from.needsVerification { parts.append(String(localized: "Not verified in Gmail: sending may fail")) }
        return parts.joined(separator: " · ")
    }
}
