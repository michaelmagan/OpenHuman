import MailFeatures
import MailModel
import OpenHumanCore
import SwiftUI
import UIKit

extension View {
    /// Everything the compose feature needs from the shell, in one place: the sending card above the mailbox (it
    /// outlives the composer sheet), the file hook for the Attach action, draft recovery on launch, and a short
    /// background task so a send in its undo window is not cut off when the app leaves the screen.
    func composeHost(_ phone: PhoneMail) -> some View {
        modifier(ComposeHost(phone: phone))
    }
}

struct ComposeHost: ViewModifier {
    let phone: PhoneMail
    @State private var holdsSend = BackgroundSendHold()

    func body(content: Content) -> some View {
        content
            .sheet(item: sendingBinding) { message in
                SendingSheet(phone: phone, message: message)
                    .presentationDetents([.medium, .large])
            }
            .task {
                let phone = phone
                phone.compose.chooseFiles = { session in phone.presentNested(.attachmentSource(session.id)) }
                phone.compose.restoreOpenDrafts()
            }
            .onChange(of: sendsOnTheirWay, initial: true) { _, count in
                holdsSend.update(sendsInFlight: count)
            }
    }

    private var sendsOnTheirWay: Int {
        phone.compose.sending.filter(\.state.isOnItsWay).count
    }

    private var sendingBinding: Binding<SendingMessage?> {
        Binding(get: { phone.compose.shownSending }, set: { if $0 == nil { phone.compose.closeSendingView() } })
    }
}

/// Asks the system for time while a send is held, so its undo window can run out and the message go.
@MainActor
final class BackgroundSendHold {
    private var task = UIBackgroundTaskIdentifier.invalid

    func update(sendsInFlight: Int) {
        if sendsInFlight > 0 {
            guard task == .invalid else { return }
            task = UIApplication.shared.beginBackgroundTask(withName: "compose.send") { [weak self] in
                MainActor.assumeIsolated { self?.end() }
            }
        } else {
            end()
        }
    }

    private func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

/// A message on its way out: the undo countdown, then its progress, a failure with Retry, or Sent.
struct SendingSheet: View {
    let phone: PhoneMail
    let message: SendingMessage
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var manager: ComposeManager { phone.compose }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.tokens.space4) {
                    progress
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(manager.sendingStatus(message, now: context.date))
                            .font(theme.body)
                            .foregroundStyle(message.state == .failed ? theme.textDanger : theme.textSecondary)
                            .accessibilityAddTraits(.updatesFrequently)
                            .accessibilityIdentifier("sending.status")
                    }
                    Divider().overlay(theme.hairline)
                    field("From", [message.from])
                    field("To", message.to)
                    if !message.cc.isEmpty { field("Cc", message.cc) }
                    if !message.bcc.isEmpty { field("Bcc", message.bcc) }
                    if !message.subject.isEmpty { row("Subject", message.subject) }
                    Divider().overlay(theme.hairline)
                    Text(message.text.isEmpty ? String(localized: "(No text)") : message.text)
                        .font(theme.body)
                        .foregroundStyle(message.text.isEmpty ? theme.textTertiary : theme.textPrimary)
                        .lineLimit(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !message.attachmentNames.isEmpty {
                        Label(message.attachmentNames.joined(separator: ", "), systemImage: "paperclip")
                            .font(theme.snippet)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(2)
                    }
                    actions
                }
                .padding(theme.tokens.space5)
            }
            .navigationTitle(Self.title(message.state))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .accessibilityIdentifier("sending.card")
        }
    }

    static func title(_ state: SendingMessage.State) -> String {
        switch state {
        case .queued, .sending, .waitingForConnection: String(localized: "Sending")
        case .sent: String(localized: "Sent")
        case .failed: String(localized: "Not sent")
        case .scheduled: String(localized: "Scheduled")
        }
    }

    @ViewBuilder private var progress: some View {
        if let current = message.step {
            HStack(spacing: theme.tokens.space3) {
                ForEach(SendingMessage.Step.allCases, id: \.self) { step in
                    let done = step.rawValue < current.rawValue || (step == .sent && current == .sent)
                    HStack(spacing: theme.tokens.space1) {
                        Image(systemName: done ? "checkmark.circle.fill" : (step == current ? "circle.inset.filled" : "circle"))
                            .foregroundStyle(done ? theme.textSuccess : (step == current ? theme.accent : theme.textTertiary))
                        Text(Self.stepTitle(step))
                            .font(step == current ? theme.bodyStrong : theme.body)
                            .foregroundStyle(step.rawValue <= current.rawValue ? theme.textPrimary : theme.textTertiary)
                    }
                    if step != SendingMessage.Step.allCases.last {
                        Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    static func stepTitle(_ step: SendingMessage.Step) -> String {
        switch step {
        case .queued: String(localized: "Queued")
        case .sending: String(localized: "Sending")
        case .sent: String(localized: "Sent")
        }
    }

    private func field(_ label: String, _ addresses: [EmailAddress]) -> some View {
        row(label, addresses.map { address in address.name.map { "\($0) <\(address.email)>" } ?? address.email }.joined(separator: ", "))
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space3) {
            Text(label)
                .foregroundStyle(theme.textSecondary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .foregroundStyle(theme.textPrimary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(theme.body)
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: theme.tokens.space3) {
            if message.offersUndo {
                button("Undo", id: "sending.undo", strong: true) {
                    let id = message.id
                    Task {
                        await manager.undoSending(id)
                        dismiss()
                    }
                }
            }
            if message.offersRetry { button("Retry", id: "sending.retry", strong: true) { manager.retrySending(message.id) } }
            if message.offersEdit { button("Edit", id: "sending.edit") { manager.editSending(message.id) } }
            if message.offersShowInSent { button("Show in Sent", id: "sending.showInSent") { manager.showSendingInSent(message.id) } }
        }
        .padding(.top, theme.tokens.space2)
    }

    private func button(_ title: LocalizedStringKey, id: String, strong: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(theme.bodyStrong)
                .foregroundStyle(strong ? theme.onAccent : theme.accent)
                .padding(.horizontal, theme.tokens.space5)
                .frame(minHeight: 44)
                .background(Capsule().fill(strong ? theme.accent : theme.accentSubtle))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
