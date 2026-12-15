import MailFeatures
import SwiftUI

/// The operators of the query as chips under the field. Tapping a chip removes it.
struct SearchTokenChips: View {
    let search: SearchModel
    @Environment(\.touch) private var theme

    var body: some View {
        let chips = search.tokens.filter(\.isChip)
        if !chips.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: theme.tokens.space2) {
                    ForEach(chips, id: \.range.lowerBound) { token in
                        Button { search.text = SearchQueryEditing.removing(token, from: search.text) } label: {
                            HStack(spacing: theme.tokens.space1) {
                                Text(title(token))
                                    .font(theme.chip)
                                    .foregroundStyle(token.isValid ? theme.textPrimary : theme.textWarning)
                                    .lineLimit(1)
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(theme.textSecondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, theme.tokens.space3)
                            .frame(minHeight: 32)
                            .background(Capsule().fill(theme.accentSubtle))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(spoken(token))
                        .accessibilityHint("Removes this filter")
                    }
                }
                .padding(.horizontal, theme.gutter)
            }
            .padding(.bottom, theme.tokens.space2)
        }
    }

    private func title(_ token: SearchToken) -> String {
        guard let op = token.operator else { return token.text }
        return (token.isNegated ? "\u{2212}" : "") + op.rawValue + ": " + token.value
    }

    private func spoken(_ token: SearchToken) -> String {
        guard let op = token.operator else { return token.text }
        return (token.isNegated ? "not " : "") + op.rawValue + " " + token.value + ", search filter"
    }
}
