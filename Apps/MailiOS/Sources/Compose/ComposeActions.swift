import MailActions
import MailFeatures
import MailModel
import SwiftUI

/// What the compose buttons do beyond sending now. The time picker itself belongs to the pickers; this asks the
/// compose manager to open it and then shows the phone's picker destination over the composer.
@MainActor
enum ComposeSendFlow {
    /// Starts "send later": the manager prepares the picker model, and the phone shows its picker over the composer.
    @discardableResult
    static func pickSendTime(_ phone: PhoneMail, _ session: ComposeSession) -> Bool {
        pickTime(phone, session, action: .sendLater, purpose: .sendLater)
    }

    /// Starts "remind me if no reply" for a message that is about to go out.
    @discardableResult
    static func pickReminder(_ phone: PhoneMail, _ session: ComposeSession) -> Bool {
        pickTime(phone, session, action: .composeRemind, purpose: .remind)
    }

    private static func pickTime(_ phone: PhoneMail, _ session: ComposeSession, action: ActionID,
                                 purpose: PhoneTimePurpose) -> Bool {
        guard phone.compose.perform(action, in: session) else { return false }
        // The overlay bridge presents the picker over the composer once the manager has raised `.time`.
        guard case .time = phone.environment.overlays.overlay else { return false }
        return true
    }

    static func cancelSendLater(_ phone: PhoneMail, _ session: ComposeSession) {
        phone.compose.perform(.cancelSendLater, in: session)
    }

    /// Whether Send is enabled: some recipient, or text waiting to become one.
    static func canSend(_ session: ComposeSession) -> Bool {
        [session.to, session.cc, session.bcc].contains {
            !$0.tokens.isEmpty || !$0.text.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }
}

struct ComposeActions: View {
    let phone: PhoneMail
    let session: ComposeSession
    @Environment(\.touch) private var theme

    var body: some View {
        HStack(spacing: theme.tokens.space3) {
            PillGroup {
                PillIconButton(systemImage: "trash", label: "Discard draft") { phone.discard(session) }
                    .accessibilityIdentifier("compose.discard")
                PillIconButton(systemImage: "paperclip", label: "Attach") {
                    phone.presentNested(.attachmentSource(session.id))
                }
                .accessibilityIdentifier("compose.attach")
                PillIconButton(systemImage: "bell", label: "Remind me if no reply", isOn: session.pendingReminder != nil) {
                    ComposeSendFlow.pickReminder(phone, session)
                }
                .accessibilityIdentifier("compose.remind")
                PillIconButton(systemImage: "calendar.badge.clock", label: "Availability") {
                    CalendarEntryPoints.showAvailability(session: session, phone: phone)
                }
                .accessibilityIdentifier("compose.availability")
            }
            Spacer()
            sendButton
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.vertical, theme.tokens.space3)
    }

    private var sendButton: some View {
        let enabled = ComposeSendFlow.canSend(session)
        return Menu {
            Button { ComposeSendFlow.pickSendTime(phone, session) } label: {
                Label(session.sendAt == nil ? "Send later…" : "Reschedule…", systemImage: "clock")
            }
            .accessibilityIdentifier("compose.sendLater")
            if session.sendAt != nil {
                Button(role: .destructive) { ComposeSendFlow.cancelSendLater(phone, session) } label: {
                    Label("Cancel send later", systemImage: "xmark")
                }
                .accessibilityIdentifier("compose.cancelSendLater")
            }
        } label: {
            Image(systemName: "paperplane.fill")
                .font(theme.icon)
                .foregroundStyle(theme.onAccent)
                .frame(width: 56, height: 56)
                .background(Circle().fill(enabled ? theme.accent : theme.accent.opacity(0.4)))
        } primaryAction: {
            phone.send(session)
        }
        .disabled(!enabled)
        .accessibilityLabel("Send")
        .accessibilityHint("Touch and hold for send later")
        .accessibilityIdentifier("compose.send")
    }
}
