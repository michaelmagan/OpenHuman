import MailFeatures
import SwiftUI

/// "Show new message": appears while the conversation is open and mail arrives in it.
struct NewMessagesPill: View {
    let count: Int
    let action: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.tokens.space2) {
                Image(systemName: "arrow.down")
                    .font(theme.smallIcon)
                Text(ReaderFormatting.newMessagesTitle(count))
                    .font(theme.subject.weight(.semibold))
            }
            .foregroundStyle(theme.onAccent)
            .padding(.horizontal, theme.tokens.space5)
            .frame(minHeight: 44)
            .background(Capsule().fill(theme.accent))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ReaderFormatting.newMessagesTitle(count))
        .accessibilityIdentifier("reader.newMessages")
    }
}
