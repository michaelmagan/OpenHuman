import MailFeatures
import MailModel
import SwiftUI

/// What sits above the results of a search: the count, the sort control, the coverage notice with "Search Gmail",
/// and save or remove for the shown query. Used by the search sheet, and by any list that shows search results.
struct SearchResultsHeader: View {
    let phone: PhoneMail
    @Environment(\.touch) private var theme

    private var search: SearchModel { phone.search }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            HStack(spacing: theme.tokens.space3) {
                if let summary = search.resultsSummary {
                    Text(summary)
                        .font(theme.date)
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer(minLength: 0)
                saveControl
            }
            if let query = search.shownQuery, phone.list?.searchStatus?.canSortByRelevance == true {
                SearchSortControl(query: query, model: phone.environment.searchRanking)
            }
            if let notice = search.coverageNotice {
                HStack(spacing: theme.tokens.space3) {
                    if notice.isSearching { ProgressView().controlSize(.small) }
                    Text(notice.text)
                        .font(theme.date)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if notice.offersGmailSearch {
                        Button(SearchCoverageNotice.searchGmailTitle) { search.searchGmail() }
                            .font(theme.date.weight(.semibold))
                            .foregroundStyle(theme.textLink)
                            .frame(minHeight: 44)
                            .accessibilityHint(SearchCoverageNotice.searchGmailHint)
                            .accessibilityIdentifier("search.gmail")
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Search coverage")
            }
        }
        .padding(.horizontal, theme.gutter)
        .padding(.bottom, theme.tokens.space2)
        .task(id: search.shownQuery) { search.followAccount() }
    }

    @ViewBuilder private var saveControl: some View {
        if let query = search.shownQuery, search.saved.canSave {
            if let existing = search.saved.saved(forQuery: query) {
                Menu {
                    Button("Remove saved search", role: .destructive) {
                        Task { await search.saved.delete(existing.id) }
                    }
                } label: {
                    Label("Saved", systemImage: "bookmark.fill").font(theme.date)
                }
                .accessibilityLabel("Saved as \(existing.name)")
            } else {
                Button {
                    Task {
                        _ = await search.saved.save(query: query)
                        if let message = search.saved.errorMessage {
                            phone.notices.post(message, style: .error, duration: NoticeCenter.infoDuration)
                        }
                    }
                } label: {
                    Label("Save", systemImage: "bookmark").font(theme.date)
                }
                .foregroundStyle(theme.textLink)
                .accessibilityLabel("Save this search")
                .accessibilityIdentifier("search.save")
            }
        }
    }
}

struct SearchSortControl: View {
    let query: String
    let model: SearchRankingModel

    var body: some View {
        Picker("Sort", selection: Binding(get: { model.sort(for: query) },
                                           set: { model.setSort($0, for: query) })) {
            ForEach(SearchSortOrder.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Sort search results")
    }
}
