import MailFeatures
import MailModel
import MailUI
import SwiftUI

/// An unsent draft at the end of its conversation: who it is for, the start of its text, Edit and Discard.
struct DraftCard: View {
    let phone: PhoneMail
    let draft: DraftSummary
    @Environment(\.touch) private var theme

    var body: some View {
        let card = ReaderDraftCard(draft)
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space2) {
                Text(card.title)
                    .font(theme.senderUnread)
                    .foregroundStyle(theme.tokens.component.row.draft.color)
                Text(card.recipients)
                    .font(theme.date)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: theme.tokens.space2)
                if let status = card.status {
                    Text(status).font(theme.date).foregroundStyle(theme.textDanger)
                }
            }
            Text(card.preview.isEmpty ? "No text" : card.preview)
                .font(theme.body)
                .foregroundStyle(card.preview.isEmpty ? theme.textTertiary : theme.textSecondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: theme.tokens.space3) {
                Button { phone.compose.continueDraft(draft) } label: {
                    Label("Edit", systemImage: "pencil")
                        .font(theme.subject.weight(.medium))
                        .foregroundStyle(theme.textLink)
                        .frame(minHeight: 44)
                        .padding(.trailing, theme.tokens.space3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reader.draft.edit")
                Button(role: .destructive) { phone.compose.discardDraft(draft) } label: {
                    Label("Discard", systemImage: "trash")
                        .font(theme.subject.weight(.medium))
                        .foregroundStyle(theme.textDanger)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reader.draft.discard")
                Spacer(minLength: 0)
            }
        }
        .padding(theme.tokens.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .contentShape(Rectangle())
        .onTapGesture { phone.compose.continueDraft(draft) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.accessibilityLabel)
    }
}
