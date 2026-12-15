import MailFeatures
import MailModel
import SwiftUI

/// The saved searches of the active account: open, rename, delete, and save the search on screen.
struct SavedSearchesSheet: View {
    let phone: PhoneMail
    @State private var renaming: SavedSearch?
    @State private var draft = ""
    @Environment(\.touch) private var theme

    private var search: SearchModel { phone.search }
    private var saved: SavedSearchesModel { search.saved }

    var body: some View {
        NavigationStack {
            List {
                if let query = search.shownQuery, saved.canSave, saved.saved(forQuery: query) == nil {
                    Section {
                        Button { Task { await save(query) } } label: {
                            Label("Save \u{201C}\(query)\u{201D}", systemImage: "bookmark")
                                .font(theme.body)
                                .lineLimit(1)
                        }
                        .accessibilityIdentifier("savedSearches.saveCurrent")
                    }
                }
                Section {
                    ForEach(saved.searches) { item in
                        Button { open(item) } label: { row(item) }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing) {
                                Button("Delete", role: .destructive) { Task { await saved.delete(item.id) } }
                            }
                            .swipeActions(edge: .leading) {
                                Button("Rename") { draft = item.name; renaming = item }.tint(theme.accent)
                            }
                            .contextMenu {
                                Button("Rename", systemImage: "pencil") { draft = item.name; renaming = item }
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    Task { await saved.delete(item.id) }
                                }
                            }
                    }
                } footer: {
                    if let message = saved.errorMessage {
                        Text(message).foregroundStyle(theme.textWarning)
                    }
                }
            }
            .overlay {
                if saved.searches.isEmpty {
                    ContentUnavailableView("No saved searches", systemImage: "bookmark",
                                           description: Text("Save a search to open it again from here."))
                }
            }
            .navigationTitle("Saved searches")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { phone.dismiss(.savedSearches) } }
            }
            .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $draft)
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Rename") {
                    if let item = renaming { Task { await saved.rename(item.id, to: draft) } }
                    renaming = nil
                }
            }
        }
        .task { search.followAccount() }
    }

    private func row(_ item: SavedSearch) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.name).font(theme.body).foregroundStyle(theme.textPrimary)
            if item.name != item.query {
                Text(item.query).font(theme.snippet).foregroundStyle(theme.textSecondary)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens this search")
    }

    private func save(_ query: String) async {
        _ = await saved.save(query: query)
    }

    private func open(_ item: SavedSearch) {
        search.open()
        search.text = item.query
        search.submit()
        phone.dismiss(.savedSearches)
    }
}
