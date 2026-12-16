import MailFeatures
import SwiftUI

/// Shown while another version of the draft exists and the writer has not chosen between the two.
struct ConflictBanner: View {
    let session: ComposeSession
    @Environment(\.touch) private var theme

    var body: some View {
        HStack(spacing: theme.tokens.space3) {
            Text(ComposeSession.conflictText)
                .font(theme.snippet)
                .foregroundStyle(theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Keep mine") { Task { await session.keepMine() } }
                .accessibilityIdentifier("compose.conflict.keepMine")
            Button("Take theirs") { Task { await session.takeTheirs() } }
                .accessibilityIdentifier("compose.conflict.takeTheirs")
        }
        .font(theme.snippet)
        .buttonStyle(.plain)
        .foregroundStyle(theme.accent)
        .frame(minHeight: 44)
        .padding(.horizontal, theme.tokens.space5)
        .accessibilityElement(children: .contain)
    }
}
