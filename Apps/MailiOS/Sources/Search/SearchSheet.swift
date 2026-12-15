import MailFeatures
import MailModel
import SwiftUI

struct SearchSheet: View {
    let phone: PhoneMail
    @FocusState private var focused: Bool
    @State private var explained: ExplainedResult?
    @State private var everywhere = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var search: SearchModel { phone.search }

    var body: some View {
        VStack(spacing: 0) {
            field
            SearchTokenChips(search: search)
            SearchScopeBar(phone: phone, everywhere: phone.router.showsAllInboxes ? $everywhere : nil)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let suggestions = search.suggestions.filter { $0.group != .saved }
                    if search.text.isEmpty { savedSection }
                    if !suggestions.isEmpty {
                        ForEach(suggestions) { suggestion in
                            Button { accept(suggestion) } label: { SuggestionRow(suggestion: suggestion) }
                                .buttonStyle(.plain)
                        }
                    }
                    if search.text.isEmpty, !search.recents.isEmpty {
                        Button("Clear recent searches", role: .destructive) { search.clearRecents() }
                            .font(theme.body)
                            .padding(.horizontal, theme.gutter)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("search.clearRecents")
                    }
                    if phone.isSearching, let list = phone.list {
                        Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
                            .padding(.vertical, theme.tokens.space2)
                        SearchResultsHeader(phone: phone)
                        ForEach(list.rows) { row in
                            Button { openResult(row.id) } label: {
                                ThreadRowView(row: row, chips: [], location: list.location, formatting: phone.formatting)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if let explanation = list.searchStatus?.explanations[row.id.rowID] {
                                    Button { explained = ExplainedResult(id: row.id.rowID, subject: row.subject,
                                                                         explanation: explanation) } label: {
                                        Label("Why this result", systemImage: "questionmark.circle")
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, theme.tokens.space8)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(theme.window.ignoresSafeArea())
        .sheet(item: $explained) { ExplainResultSheet(result: $0) }
        .onAppear { focused = !phone.isRendering }
        .task(id: search.text) { await search.refreshPeople() }
        .onDisappear {
            if !phone.isSearching { search.close() }
            phone.dismiss(.search)
        }
    }

    @ViewBuilder private var savedSection: some View {
        let saved = Array(search.saved.searches.prefix(SearchSuggestions.maxSaved))
        if !saved.isEmpty {
            ForEach(saved) { item in
                Button { open(item) } label: {
                    SuggestionRow(symbol: "bookmark", title: item.name,
                                 detail: item.name == item.query ? nil : item.query,
                                 hint: SearchSuggestion.Group.saved.rawValue)
                }
                .buttonStyle(.plain)
            }
            if search.saved.searches.count > saved.count {
                Button("All saved searches") { phone.present(.savedSearches) }
                    .font(theme.body)
                    .foregroundStyle(theme.textLink)
                    .padding(.horizontal, theme.gutter)
                    .frame(minHeight: 44)
            }
        }
    }

    private func open(_ saved: SavedSearch) {
        search.text = saved.query
        run()
    }

    private var searchesEverywhere: Bool { everywhere && phone.router.showsAllInboxes }

    /// Runs the field's query: in the account, or over every account when the pill is on.
    private func run() {
        if searchesEverywhere, runEverywhere() { dismiss(); return }
        search.submit()
        if phone.isSearching { dismiss() }
    }

    private func runEverywhere() -> Bool {
        let query = search.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return false }
        search.remember(query)
        search.close()
        guard phone.router.goToAllInboxes(), let unified = phone.router.unifiedInbox else { return false }
        unified.setSearchAllAccounts(true)
        unified.setQuery(query)
        return true
    }

    private var field: some View {
        HStack(spacing: theme.tokens.space3) {
            HStack(spacing: theme.tokens.space2) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(theme.textTertiary)
                    .accessibilityHidden(true)
                TextField("", text: Binding(get: { search.text }, set: { search.text = $0 }),
                          prompt: Text("Search mail").foregroundStyle(theme.textTertiary))
                    .font(theme.body)
                    .foregroundStyle(theme.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($focused)
                    .onSubmit(submit)
                    .accessibilityLabel("Search mail")
                    .accessibilityIdentifier("search.field")
                if !search.text.isEmpty {
                    Button { search.text = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear the search")
                }
            }
            .padding(.horizontal, theme.tokens.space4)
            .frame(minHeight: 48)
            .background(Capsule().fill(theme.pill))
            .overlay(Capsule().strokeBorder(theme.elevatedBorder, lineWidth: theme.tokens.borderWidthHairline))
            Button("Cancel") { phone.closeSearch() }
                .font(theme.body)
                .foregroundStyle(theme.textLink)
                .accessibilityIdentifier("search.cancel")
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.vertical, theme.tokens.space3)
    }

    private func submit() { run() }

    private func accept(_ suggestion: SearchSuggestion) {
        if searchesEverywhere, suggestion.kind == .recent || suggestion.kind == .saved {
            search.text = suggestion.replacement
            run()
            return
        }
        search.accept(suggestion)
        if phone.isSearching, search.text == phone.search.shownQuery { dismiss() }
        focused = true
    }

    private func openResult(_ key: ThreadKey) {
        dismiss()
        phone.open(key)
    }
}

struct SuggestionRow: View {
    let symbol: String
    let title: String
    let detail: String?
    let hint: String
    @Environment(\.touch) private var theme

    init(suggestion: SearchSuggestion) {
        self.symbol = Self.symbol(for: suggestion.kind)
        self.title = suggestion.title
        self.detail = suggestion.detail
        self.hint = suggestion.group.rawValue
    }

    init(symbol: String, title: String, detail: String?, hint: String) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.hint = hint
    }

    var body: some View {
        HStack(spacing: theme.tokens.space3) {
            Image(systemName: symbol)
                .font(theme.smallIcon)
                .foregroundStyle(theme.textSecondary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(theme.body)
                    .foregroundStyle(theme.textPrimary)
                if let detail {
                    Text(detail)
                        .font(theme.snippet)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, theme.gutter)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(hint)
    }

    private static func symbol(for kind: SearchSuggestion.Kind) -> String {
        switch kind {
        case .recent: "clock.arrow.circlepath"
        case .person: "person"
        case .label: "tag"
        case .operator: "line.3.horizontal.decrease"
        case .saved: "bookmark"
        }
    }
}

struct ExplainedResult: Identifiable {
    let id: Int64
    let subject: String
    let explanation: SearchScoreExplanation
}

struct ExplainResultSheet: View {
    let result: ExplainedResult
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let match = result.explanation.match { row("Match", match) }
                    if let together = result.explanation.wordsTogether { row("Words together", together ? "Yes" : "No") }
                }
                Section("Ranking") {
                    ForEach(result.explanation.parts, id: \.label) { part in
                        row(part.label, part.points.formatted(.number.precision(.fractionLength(0...2))))
                    }
                }
            }
            .navigationTitle("Why this result")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(theme.body).foregroundStyle(theme.textPrimary)
            Spacer(minLength: 0)
            Text(value).font(theme.body).foregroundStyle(theme.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}
