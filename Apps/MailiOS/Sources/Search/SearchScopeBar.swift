import MailFeatures
import MailModel
import SwiftUI

/// Pills that add or remove a filter of the query: a place, a state, or a label.
struct SearchScopeBar: View {
    let phone: PhoneMail
    /// Set when the search can cover every account; the pill switches it.
    var everywhere: Binding<Bool>?
    @Environment(\.touch) private var theme

    private var search: SearchModel { phone.search }

    private var labels: [String] {
        (phone.active?.labels ?? []).filter { $0.kind == .user && !$0.isHidden }.map(\.name)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: theme.tokens.space2) {
                if let everywhere {
                    Button { everywhere.wrappedValue.toggle() } label: {
                        pill("All accounts", symbol: "tray.2", on: everywhere.wrappedValue)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(everywhere.wrappedValue ? .isSelected : [])
                    .accessibilityIdentifier("search.allAccounts")
                }
                ForEach(SearchScope.all) { scope in
                    let on = SearchQueryEditing.isOn(scope.op, scope.value, in: search.text)
                    Button {
                        search.text = SearchQueryEditing.toggling(scope.op, scope.value, in: search.text,
                                                                  exclusive: scope.exclusive)
                    } label: {
                        pill(scope.title, symbol: scope.symbol, on: on)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                if !labels.isEmpty {
                    Menu {
                        ForEach(labels, id: \.self) { name in
                            let on = SearchQueryEditing.isOn(.label, name, in: search.text)
                            Button { search.text = SearchQueryEditing.toggling(.label, name, in: search.text) } label: {
                                if on { Label(name, systemImage: "checkmark") } else { Text(name) }
                            }
                        }
                    } label: {
                        pill("Label", symbol: "tag", on: labels.contains { SearchQueryEditing.isOn(.label, $0, in: search.text) })
                    }
                    .accessibilityLabel("Filter by label")
                }
            }
            .padding(.horizontal, theme.gutter)
        }
        .padding(.bottom, theme.tokens.space2)
    }

    private func pill(_ title: String, symbol: String, on: Bool) -> some View {
        HStack(spacing: theme.tokens.space1) {
            Image(systemName: symbol).font(.caption).accessibilityHidden(true)
            Text(title).font(theme.chip)
        }
        .foregroundStyle(on ? theme.textPrimary : theme.textSecondary)
        .padding(.horizontal, theme.tokens.space3)
        .frame(minHeight: 32)
        .background(Capsule().fill(on ? theme.accentSubtle : theme.pill))
        .overlay(Capsule().strokeBorder(theme.elevatedBorder, lineWidth: theme.tokens.borderWidthHairline))
        .contentShape(Capsule())
    }
}
