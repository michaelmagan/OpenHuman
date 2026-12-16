import Contacts
import MailFeatures
import MailModel
import OpenHumanCore
import SwiftUI

/// Address suggestions from the Contacts app, next to the history-based ones the session already offers.
enum ContactSuggester {
    @MainActor private static var asked = false

    static var isAllowed: Bool {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: true
        default: false
        }
    }

    /// Asks once per launch, and only while the status is undecided, the first time the writer types in a field.
    @MainActor
    static func requestAccessIfUndecided() async {
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined, !asked else { return }
        asked = true
        _ = try? await CNContactStore().requestAccess(for: .contacts)
    }

    @MainActor static func suggestions(matching text: String, limit: Int = RecipientFieldModel.maxSuggestions) async -> [EmailAddress] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2, isAllowed else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [EmailAddress] in
            let store = CNContactStore()
            let keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                        CNContactEmailAddressesKey as CNKeyDescriptor]
            let found = (try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: query),
                                                    keysToFetch: keys)) ?? []
            var out: [EmailAddress] = []
            for contact in found {
                let name = CNContactFormatter.string(from: contact, style: .fullName)
                for value in contact.emailAddresses {
                    out.append(EmailAddress(name: name?.isEmpty == false ? name : nil, email: value.value as String))
                    if out.count >= limit { return out }
                }
            }
            return out
        }.value
    }
}

enum RecipientSuggestions {
    /// History first, then contacts, each address once whatever its case, at most `limit` in all.
    @MainActor static func merge(history: [EmailAddress], contacts: [EmailAddress], limit: Int = RecipientFieldModel.maxSuggestions,
                      excluding tokens: [EmailAddress] = []) -> [EmailAddress] {
        var seen = Set(tokens.map { $0.email.lowercased() })
        var out: [EmailAddress] = []
        for address in history + contacts where seen.insert(address.email.lowercased()).inserted {
            out.append(address)
            if out.count == limit { break }
        }
        return out
    }
}

struct RecipientRow<Trailing: View>: View {
    @Bindable var field: RecipientFieldModel
    var focus: FocusState<ComposeSheet.Field?>.Binding
    let focusValue: ComposeSheet.Field
    @ViewBuilder let trailing: Trailing
    @State private var contacts: [EmailAddress] = []
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: theme.tokens.space3) {
                Text(field.title)
                    .font(theme.subject)
                    .foregroundStyle(theme.textTertiary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: theme.tokens.space2) {
                        FlowTokens(field: field)
                        input
                    }
                }
                trailing
            }
            .padding(.horizontal, theme.tokens.space5)
            .frame(minHeight: 50)
            suggestionList
        }
        .task(id: field.text) {
            guard focus.wrappedValue == focusValue else {
                contacts = []
                return
            }
            await ContactSuggester.requestAccessIfUndecided()
            contacts = await ContactSuggester.suggestions(matching: field.text)
        }
    }

    private var input: some View {
        TextField("", text: $field.text)
            .font(theme.subject)
            .foregroundStyle(theme.textPrimary)
            .keyboardType(.emailAddress)
            .textContentType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused(focus, equals: focusValue)
            .submitLabel(.next)
            .onSubmit { _ = field.commit() }
            .onChange(of: field.text) { _, value in
                if value.hasSuffix(",") || value.hasSuffix(";") { _ = field.commitText() }
            }
            .accessibilityLabel(field.title)
            .accessibilityIdentifier("compose.\(field.kind.rawValue)")
            .frame(minWidth: 160)
    }

    @ViewBuilder private var suggestionList: some View {
        let shown = RecipientSuggestions.merge(history: field.suggestions, contacts: contacts, excluding: field.tokens)
        ForEach(shown, id: \.email) { suggestion in
            Button { field.accept(suggestion) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(suggestion.name ?? suggestion.email)
                        .font(theme.bodyStrong)
                        .foregroundStyle(theme.textPrimary)
                    if suggestion.name != nil {
                        Text(suggestion.email)
                            .font(theme.snippet)
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, theme.tokens.space5)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("compose.suggestion")
        }
    }
}

extension RecipientRow where Trailing == EmptyView {
    init(field: RecipientFieldModel, focus: FocusState<ComposeSheet.Field?>.Binding, focusValue: ComposeSheet.Field) {
        self.init(field: field, focus: focus, focusValue: focusValue) { EmptyView() }
    }
}

struct FlowTokens: View {
    let field: RecipientFieldModel
    @Environment(\.touch) private var theme

    var body: some View {
        if !field.tokens.isEmpty {
            HStack(spacing: theme.tokens.space1) {
                ForEach(field.tokens, id: \.email) { address in
                    Button { field.remove(address) } label: {
                        Text(RecipientParser.displayName(address))
                            .font(theme.subject)
                            .foregroundStyle(RecipientParser.isValid(address.email) ? theme.textPrimary : theme.textDanger)
                            .lineLimit(1)
                            .padding(.horizontal, theme.tokens.space2)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(theme.accentSubtle))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(address.email)
                    .accessibilityHint("Removes this recipient")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
