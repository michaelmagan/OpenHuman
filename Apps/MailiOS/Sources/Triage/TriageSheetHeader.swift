import SwiftUI

/// The title row of a triage sheet: a centered title and a close button, as on the other phone sheets.
struct TriageSheetHeader: View {
    let title: String
    let close: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        ZStack {
            Text(title)
                .font(theme.headline)
                .foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            HStack {
                CircleIconButton(systemImage: "xmark", label: "Close", size: 44, action: close)
                Spacer()
            }
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.top, theme.tokens.space4)
        .padding(.bottom, theme.tokens.space3)
    }
}

/// One tappable row of a triage sheet's card.
struct TriageSheetRow<Trailing: View>: View {
    let title: String
    var detail: String?
    var symbol: String?
    var isDestructive = false
    @ViewBuilder var trailing: Trailing
    let action: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.tokens.space3) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(theme.smallIcon)
                        .foregroundStyle(isDestructive ? theme.textDanger : theme.textSecondary)
                        .frame(width: 28)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(theme.body)
                        .foregroundStyle(isDestructive ? theme.textDanger : theme.textPrimary)
                        .multilineTextAlignment(.leading)
                    if let detail {
                        Text(detail)
                            .font(theme.snippet)
                            .foregroundStyle(theme.textSecondary)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
                trailing
            }
            .padding(.horizontal, theme.tokens.space5)
            .padding(.vertical, theme.tokens.space2)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension TriageSheetRow where Trailing == EmptyView {
    init(title: String, detail: String? = nil, symbol: String? = nil, isDestructive: Bool = false,
         action: @escaping () -> Void) {
        self.init(title: title, detail: detail, symbol: symbol, isDestructive: isDestructive, trailing: { EmptyView() },
                  action: action)
    }
}

struct TriageSheetDivider: View {
    @Environment(\.touch) private var theme

    var body: some View {
        Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
            .padding(.leading, theme.tokens.space5)
    }
}
