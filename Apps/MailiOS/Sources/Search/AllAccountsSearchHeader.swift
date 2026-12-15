import MailFeatures
import SwiftUI

/// Above the rows of a search over every account: what is searched, and a way back to All inboxes.
struct AllAccountsSearchHeader: View {
    let model: AllInboxesModel
    @Environment(\.touch) private var theme

    var body: some View {
        if model.searchAllAccounts, model.isSearchActive {
            HStack(spacing: theme.tokens.space3) {
                if model.isSearching { ProgressView().controlSize(.small) }
                Text("All accounts: \(model.query)")
                    .font(theme.date)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Clear") {
                    model.setQuery("")
                    model.setSearchAllAccounts(false)
                }
                .font(theme.date.weight(.semibold))
                .foregroundStyle(theme.textLink)
                .frame(minHeight: 44)
                .accessibilityLabel("Clear the search over all accounts")
                .accessibilityIdentifier("search.allAccounts.clear")
            }
            .padding(.horizontal, theme.gutter)
            .accessibilityElement(children: .contain)
        }
    }
}
