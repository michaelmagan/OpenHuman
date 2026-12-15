import MailFeatures
import MailModel
import SwiftUI

struct MailboxesSheet: View {
    let phone: PhoneMail
    @State private var collapsed: Set<MailLocation> = []
    @State private var namingLabel = false
    @State private var newLabelName = ""
    @State private var renaming: LabelInfo?
    @State private var deleting: LabelInfo?
    @Environment(\.touch) private var theme

    var body: some View {
        NavigationStack {
            List {
                if phone.router.showsAccountSwitcher {
                    Section("Accounts") {
                        ForEach(phone.router.accounts) { state in
                            let current = state.id == phone.active?.id
                            Button { phone.router.switchAccount(to: state.id) } label: {
                                row(title: state.account.email, symbol: "person.crop.circle", count: nil, selected: current)
                            }
                            .listRowBackground(theme.sidebar)
                        }
                    }
                }
                Section {
                    if phone.router.showsAllInboxes {
                        Button {
                            if phone.router.goToAllInboxes() { phone.dismiss(.mailboxes) }
                        } label: {
                            row(title: "All inboxes", symbol: "tray.2", count: phone.router.allInboxesUnread,
                                selected: phone.router.isAllInboxesShown)
                        }
                        .listRowBackground(theme.sidebar)
                        .accessibilityIdentifier("mailboxes.allInboxes")
                    }
                    ForEach(visibleItems) { entry in
                        let item = entry.item
                        HStack(spacing: 0) {
                            Button { phone.go(to: item.location) } label: {
                                row(title: item.title, symbol: item.symbol, count: item.count,
                                    selected: item.location == phone.active?.location && !phone.router.isAllInboxesShown,
                                    depth: item.depth)
                            }
                            .buttonStyle(.borderless)
                            if entry.isParent { foldButton(item) }
                        }
                        .contextMenu {
                            if let label = editableLabel(for: item) {
                                LabelEditMenu(label: label, renaming: $renaming, deleting: $deleting)
                            }
                        }
                        .listRowBackground(theme.sidebar)
                    }
                    if phone.active != nil, phone.environment.actions.threadActions != nil {
                        Button { namingLabel = true } label: {
                            row(title: "New label", symbol: "plus", count: nil, selected: false)
                        }
                        .listRowBackground(theme.sidebar)
                        .accessibilityIdentifier("mailboxes.newLabel")
                    }
                }
                Section {
                    Button { phone.present(.savedSearches) } label: {
                        row(title: "Saved searches", symbol: "magnifyingglass", count: nil, selected: false)
                    }
                    .listRowBackground(theme.sidebar)
                    .accessibilityIdentifier("mailboxes.savedSearches")
                    Button { phone.presentCalendar() } label: {
                        row(title: "Calendar", symbol: "calendar", count: nil, selected: false)
                    }
                    .listRowBackground(theme.sidebar)
                    .accessibilityIdentifier("mailboxes.calendar")
                }
            }
            .scrollContentBackground(.hidden)
            .background(theme.sidebar)
            .alert("New label", isPresented: $namingLabel) {
                TextField("Name", text: $newLabelName)
                Button("Create") { createLabel() }
                Button("Cancel", role: .cancel) { newLabelName = "" }
            }
            .labelEditPrompts(renaming: $renaming, deleting: $deleting, handler: phone.environment.actions.threadActions)
            .navigationTitle("Mailboxes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { phone.dismiss(.mailboxes) }
                }
            }
        }
    }

    /// The sidebar items with the children of a folded label left out.
    private var visibleItems: [SidebarEntry] {
        let items = phone.active?.sidebarItems ?? []
        var result: [SidebarEntry] = []
        var hiddenBelow: Int?
        for (index, item) in items.enumerated() {
            if let depth = hiddenBelow {
                if item.depth > depth { continue }
                hiddenBelow = nil
            }
            let isParent = index + 1 < items.count && items[index + 1].depth > item.depth
            result.append(SidebarEntry(item: item, isParent: isParent))
            if isParent, collapsed.contains(item.location) { hiddenBelow = item.depth }
        }
        return result
    }

    private func foldButton(_ item: SidebarItem) -> some View {
        let folded = collapsed.contains(item.location)
        return Button {
            if folded { collapsed.remove(item.location) } else { collapsed.insert(item.location) }
        } label: {
            Image(systemName: folded ? "chevron.right" : "chevron.down")
                .font(theme.caption)
                .foregroundStyle(theme.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(folded ? "Show labels in \(item.title)" : "Hide labels in \(item.title)")
    }

    /// The label behind a sidebar row, when it is one of the user's own.
    private func editableLabel(for item: SidebarItem) -> LabelInfo? {
        guard phone.environment.actions.threadActions != nil, case let .label(id) = item.location,
              let label = phone.active?.labels.first(where: { $0.labelID == id }), label.isUserEditable else { return nil }
        return label
    }

    private func createLabel() {
        let name = newLabelName.trimmingCharacters(in: .whitespacesAndNewlines)
        newLabelName = ""
        guard !name.isEmpty, let account = phone.active?.id else { return }
        phone.environment.actions.threadActions?.createLabel(named: name, account: account, applyTo: [], host: phone.router)
    }

    private func row(title: String, symbol: String, count: Int?, selected: Bool, depth: Int = 0) -> some View {
        HStack(spacing: theme.tokens.space3) {
            Image(systemName: symbol)
                .font(theme.smallIcon)
                .foregroundStyle(selected ? theme.accent : theme.textSecondary)
                .frame(width: 28)
                .accessibilityHidden(true)
            Text(title)
                .font(selected ? theme.bodyStrong : theme.body)
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let count, count > 0 {
                Text("\(count)")
                    .font(theme.snippet)
                    .foregroundStyle(theme.textSecondary)
            }
        }
        .padding(.leading, CGFloat(depth) * theme.tokens.space4)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarEntry: Identifiable {
    let item: SidebarItem
    let isParent: Bool
    var id: MailLocation { item.location }
}
