import MailFeatures
import MailModel
import SwiftUI

/// What the writer needs to know above the body: a notice, a draft conflict, a scheduled send, a failed one and
/// the local-only and link warnings.
struct ComposeBanners: View {
    let phone: PhoneMail
    let session: ComposeSession
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let notice = session.notice { noticeLine(notice) }
            if session.offersConflictChoice { ConflictBanner(session: session) }
            if case .localOnly(let why) = session.saveState { line("lock", why, tone: .quiet) }
            if let link = session.linkBanner {
                line("exclamationmark.triangle", link, tone: .warning)
                if session.linkTriedBcc {
                    line("info.circle", String(localized: "This link tried to add a Bcc recipient; it was ignored."), tone: .quiet)
                }
            }
            if session.draftStatus == .failed, let error = session.draftError {
                line("exclamationmark.triangle", String(localized: "Not sent: \(error)."), tone: .warning)
            } else if let sendAt = session.sendAt {
                Button { phone.presentNested(.sendLater(session.id)) } label: {
                    line("paperplane", String(localized: "Sends at \(phone.compose.formatSendAt(sendAt))"), tone: .accent)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Reschedule or cancel")
                .accessibilityIdentifier("compose.scheduled")
            }
            if let reminder = session.pendingReminder { reminderLine(reminder) }
        }
    }

    private enum Tone { case quiet, warning, accent }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .quiet: theme.textSecondary
        case .warning: theme.textWarning
        case .accent: theme.accent
        }
    }

    private func line(_ symbol: String, _ text: String, tone: Tone) -> some View {
        Label(text, systemImage: symbol)
            .font(theme.snippet)
            .foregroundStyle(color(tone))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, theme.tokens.space5)
            .padding(.vertical, theme.tokens.space2)
    }

    private func noticeLine(_ notice: ComposeSession.Notice) -> some View {
        HStack(spacing: theme.tokens.space3) {
            Image(systemName: notice.kind == .info ? "info.circle" : "exclamationmark.triangle")
                .accessibilityHidden(true)
            Text(notice.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if notice.offersSendAgain {
                Button("Send again") { phone.send(session) }
                    .foregroundStyle(theme.accent)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("compose.notice.sendAgain")
            }
            Button { session.notice = nil } label: {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss")
        }
        .buttonStyle(.plain)
        .font(theme.snippet)
        .foregroundStyle(notice.kind == .error ? theme.textDanger : theme.textSecondary)
        .padding(.horizontal, theme.tokens.space5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.notice")
    }

    private func reminderLine(_ reminder: ComposeSession.PendingReminder) -> some View {
        HStack(spacing: theme.tokens.space3) {
            Label(String(localized: "Remind me \(phone.compose.formatSendAt(reminder.dueAt))"), systemImage: "bell")
                .font(theme.snippet)
                .foregroundStyle(theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { session.clearPendingReminder() } label: {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.textTertiary)
            .accessibilityLabel("Remove the reminder")
        }
        .padding(.horizontal, theme.tokens.space5)
        .accessibilityIdentifier("compose.reminder")
    }
}
