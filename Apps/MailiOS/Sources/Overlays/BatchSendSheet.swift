import MailFeatures
import MailModel
import SwiftUI

/// Confirms sending several drafts at once: who gets them, which stay behind and why.
struct BatchSendSheet: View {
    let phone: PhoneMail
    @State private var model: BatchSendModel?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let model {
                BatchSendContent(model: model)
                    .onChange(of: model.isClosed) { _, closed in if closed { dismiss() } }
                    .onDisappear {
                        model.close()
                        release(model)
                    }
            } else {
                Color.clear
            }
        }
        .onAppear { if model == nil { model = adopt() } }
    }

    private func release(_ model: BatchSendModel) {
        let overlays = phone.environment.overlays
        if case .batchSend(let shown) = overlays.overlay, shown === model { overlays.overlay = .none }
    }

    // Why: the confirmation is built from the checked drafts by the compose manager, which publishes it
    private func adopt() -> BatchSendModel? {
        let overlays = phone.environment.overlays
        if case .batchSend(let shown) = overlays.overlay {
            overlays.overlay = .none
            return shown
        }
        dismiss()
        return nil
    }
}

private struct BatchSendContent: View {
    @Bindable var model: BatchSendModel
    @Environment(\.touch) private var theme

    var body: some View {
        PickerChrome(title: model.title, onClose: { model.close() }) {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.tokens.space4) {
                    Text(model.summary).font(theme.snippet).foregroundStyle(theme.textSecondary)
                    if !model.lines.isEmpty {
                        list(model.lines)
                        Button { model.toggleReminders() } label: {
                            HStack(alignment: .top, spacing: theme.tokens.space3) {
                                Image(systemName: model.remindersOn ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(model.remindersOn ? theme.accent : theme.textTertiary)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.reminderTitle).font(theme.body).foregroundStyle(theme.textPrimary)
                                    Text(model.reminderDetail).font(theme.date).foregroundStyle(theme.textSecondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(theme.tokens.space4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .cardSurface()
                        .accessibilityAddTraits(model.remindersOn ? .isSelected : [])
                        Button { model.confirm() } label: {
                            Text(model.confirmTitle)
                                .font(theme.bodyStrong)
                                .foregroundStyle(theme.onAccent)
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .background(RoundedRectangle(cornerRadius: theme.radiusCard).fill(theme.accent))
                        }
                        .buttonStyle(.plain)
                        .disabled(!model.canConfirm)
                        Text(model.undoNote).font(theme.date).foregroundStyle(theme.textTertiary)
                    }
                    if let title = model.skippedTitle {
                        Text(title).font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
                            .padding(.top, theme.tokens.space2)
                        list(model.skippedLines)
                    }
                }
                .padding(.horizontal, theme.tokens.space4)
                .padding(.top, theme.tokens.space3)
                .padding(.bottom, theme.tokens.space8)
            }
        }
    }

    private func list(_ lines: [BatchSendModel.Line]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.subject).font(theme.body).foregroundStyle(theme.textPrimary).lineLimit(1)
                    Text(line.detail).font(theme.date)
                        .foregroundStyle(line.isWarning ? theme.textWarning : theme.textSecondary)
                        .lineLimit(2)
                }
                .padding(.horizontal, theme.tokens.space5)
                .padding(.vertical, theme.tokens.space3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if index < lines.count - 1 { PickerRowSeparator() }
            }
        }
        .cardSurface()
    }
}
