import MailFeatures
import MailModel
import OpenHumanCore
import SwiftUI

/// Full-screen pager over agent-written drafts: send, edit, keep, skip or discard each in turn.
struct ReviewQueueScreen: View {
    let phone: PhoneMail
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme
    @State private var showsChanges = false

    private var model: ReviewQueueModel { phone.environment.review }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            content
            if let row = model.current, row.draft != nil, row.outcome == nil, !model.isFinished { actionBar(row) }
        }
        .background(theme.window.ignoresSafeArea())
        .onAppear {
            if let account = phone.active?.id { model.showPending(account: account) }
        }
        .onDisappear { model.close() }
        .onChange(of: model.cursor) { _, _ in showsChanges = false }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review queue")
    }

    // MARK: Bars

    private var topBar: some View {
        ZStack {
            Text(model.rows.isEmpty ? String(localized: "Review queue")
                 : String(localized: "Review · \(model.cursor + 1) of \(model.rows.count)"))
                .font(theme.headline)
                .foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            HStack {
                CircleIconButton(systemImage: "xmark", label: "Close", size: 44) { dismiss() }
                Spacer()
                PillGroup(height: 44) {
                    PillIconButton(systemImage: "chevron.left", label: "Previous draft") { _ = model.previous() }
                        .disabled(model.cursor == 0)
                    PillIconButton(systemImage: "chevron.right", label: "Next draft") { _ = model.next() }
                        .disabled(model.cursor + 1 >= model.rows.count)
                }
            }
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.vertical, theme.tokens.space2)
    }

    private func actionBar(_ row: ReviewQueueModel.Row) -> some View {
        HStack(spacing: theme.tokens.space2) {
            barButton("Discard", systemImage: "trash", tint: theme.textDanger) { _ = model.discard() }
            barButton("Keep", systemImage: "tray") { _ = model.keep() }
            barButton("Skip", systemImage: "forward") { _ = model.skip() }
            barButton("Edit", systemImage: "pencil") { edit(row) }
            Button { _ = model.send() } label: {
                Label("Send", systemImage: "paperplane.fill")
                    .labelStyle(.titleAndIcon)
                    .font(theme.bodyStrong)
                    .foregroundStyle(theme.onAccent)
                    .padding(.horizontal, theme.tokens.space4)
                    .frame(minHeight: 48)
                    .background(Capsule().fill(theme.accent))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.vertical, theme.tokens.space3)
        .frame(maxWidth: .infinity)
        .bottomBarBackground(theme.window)
    }

    private func barButton(_ title: String, systemImage: String, tint: Color? = nil,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage).font(theme.smallIcon)
                Text(title).font(theme.caption)
            }
            .foregroundStyle(tint ?? theme.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    // The composer is a sheet on the shell, which cannot present while this screen covers it
    private func edit(_ row: ReviewQueueModel.Row) {
        guard let key = row.draft?.id else { return }
        let manager = phone.compose
        dismiss()
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            _ = await manager.openDraft(key).value
        }
    }

    // MARK: Card

    @ViewBuilder
    private var content: some View {
        if model.isFinished {
            VStack(spacing: theme.tokens.space4) {
                Text(model.summary).font(theme.title).foregroundStyle(theme.textPrimary)
                    .multilineTextAlignment(.center)
                Button("Back to inbox") { dismiss() }.font(theme.bodyStrong)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let row = model.current {
            if let draft = row.draft, row.outcome == nil {
                card(draft)
            } else {
                message(row.outcome == nil ? title(row) : subtitle(row))
            }
        } else {
            message(String(localized: "No agent drafts are waiting for review."))
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(theme.body).foregroundStyle(theme.textSecondary)
            .multilineTextAlignment(.center)
            .padding(theme.tokens.space6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func title(_ row: ReviewQueueModel.Row) -> String {
        switch row.state {
        case .accountNotSetUp: String(localized: "Account not set up")
        case .notFound: String(localized: "Not found")
        case .loading: String(localized: "Loading…")
        default: String(localized: "No longer a draft")
        }
    }

    private func subtitle(_ row: ReviewQueueModel.Row) -> String {
        switch row.outcome {
        case .sent?: String(localized: "Sending")
        case .kept?: String(localized: "Kept")
        case .discarded?: String(localized: "Discarded")
        case nil: ""
        }
    }

    private func card(_ draft: DraftSummary) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.tokens.space4) {
                if let context = model.context { contextBlock(context) }
                if let note = draft.agentNote, !note.isEmpty {
                    Text(note).font(theme.snippet).foregroundStyle(theme.textSecondary)
                        .accessibilityLabel("Agent note: \(note)")
                }
                if draft.hasRemoteConflict { conflict }
                draftBlock(draft)
                if let changes = model.changes { changesBlock(changes) }
            }
            .padding(.horizontal, theme.tokens.space4)
            .padding(.top, theme.tokens.space2)
            .padding(.bottom, theme.tokens.space6)
        }
        .id(draft.id)
        .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { value in
            guard abs(value.translation.width) > abs(value.translation.height) * 2 else { return }
            if value.translation.width < -80 { _ = model.next() } else if value.translation.width > 80 { _ = model.previous() }
        })
    }

    private func contextBlock(_ context: ReviewContext) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space3) {
            if context.olderCount > 0 {
                Text("\(context.olderCount) earlier messages").font(theme.date).foregroundStyle(theme.textTertiary)
            }
            ForEach(context.recent) { message in
                VStack(alignment: .leading, spacing: 2) {
                    Text(message.from.map { $0.name ?? $0.email } ?? "").font(theme.sender)
                    Text(message.snippet).font(theme.snippet).lineLimit(3)
                }
                .foregroundStyle(theme.textSecondary)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(theme.tokens.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: theme.radiusCard).fill(theme.sunken))
    }

    private func draftBlock(_ draft: DraftSummary) -> some View {
        let flags = model.recipientFlags ?? ReviewRecipientFlags()
        return VStack(alignment: .leading, spacing: theme.tokens.space3) {
            recipientLine("To", draft.fields.to, flags: flags)
            if !draft.fields.cc.isEmpty { recipientLine("Cc", draft.fields.cc, flags: flags) }
            Text(draft.fields.subject.isEmpty ? String(localized: "(no subject)") : draft.fields.subject)
                .font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
            Text(ReviewDiff.plainText(draft.fields))
                .font(theme.body)
                .foregroundStyle(theme.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(theme.tokens.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func recipientLine(_ label: String, _ people: [EmailAddress], flags: ReviewRecipientFlags) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space3) {
            Text(label).font(theme.date).foregroundStyle(theme.textTertiary).frame(width: 24, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(people, id: \.email) { person in
                    let lower = person.email.lowercased()
                    VStack(alignment: .leading, spacing: 0) {
                        Text(person.name.map { "\($0) <\(person.email)>" } ?? person.email)
                            .font(theme.snippet).foregroundStyle(theme.textPrimary)
                        if flags.newRecipients.contains(lower) {
                            Text("New recipient").font(theme.chip).foregroundStyle(theme.textWarning)
                        }
                        if flags.externalRecipients.contains(lower) {
                            Text("External").font(theme.chip).foregroundStyle(theme.textTertiary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func changesBlock(_ changes: ReviewChanges) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space3) {
            Toggle(isOn: $showsChanges) {
                Text(changes.isEmpty ? "Changes since agent draft: none" : "Changes since agent draft")
                    .font(theme.body)
            }
            .disabled(changes.isEmpty)
            if showsChanges, !changes.isEmpty { diffText(changes) }
        }
    }

    private func diffText(_ changes: ReviewChanges) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            if !changes.changedFields.isEmpty {
                Text("Changed: \(changes.changedFields.joined(separator: ", "))")
                    .font(theme.snippet).foregroundStyle(theme.textSecondary)
            }
            changes.body.reduce(Text("")) { text, run in
                let piece = Text(run.text + " ")
                switch run.op {
                case .same: return text + piece
                case .added: return text + piece.foregroundColor(theme.textSuccess).bold()
                case .removed: return text + piece.foregroundColor(theme.textDanger).strikethrough()
                }
            }
            .font(theme.body)
            .textSelection(.enabled)
        }
    }

    private var conflict: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space3) {
            Text("The agent changed this draft after you edited it.")
                .font(theme.bodyStrong).foregroundStyle(theme.textWarning)
            if let changes = model.conflictChanges { diffText(changes) }
            HStack(spacing: theme.tokens.space3) {
                Button("Keep my version") { _ = model.resolveConflict(.keepLocal) }
                Button("Use the agent's version") { _ = model.resolveConflict(.takeRemote) }
            }
            .font(theme.body)
        }
        .padding(theme.tokens.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: theme.radiusCard).fill(theme.warningSubtle))
    }
}
