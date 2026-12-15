import MailFeatures
import MailModel
import SwiftUI

/// The inline cards above the list: the cleanup suggestion and what the app learned from what you archive.
struct SuggestionBanners: View {
    let phone: PhoneMail

    var body: some View {
        if phone.router.mode == .list, let account = phone.active?.id {
            if let cleanup = phone.environment.archiveSuggestion, let suggestion = cleanup.suggestion,
               suggestion.account == account {
                ArchiveSuggestionCard(model: cleanup, suggestion: suggestion)
            } else if let learned = phone.environment.learning.bannerSuggestion(account: account) {
                LearnedSuggestionCard(center: phone.environment.learning, suggestion: learned)
            }
        }
    }
}

struct SuggestionCard<Actions: View>: View {
    let symbol: String
    let text: String
    var footnote: String?
    var footnoteIsError = false
    @ViewBuilder let actions: Actions
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space3) {
                Image(systemName: symbol)
                    .font(theme.smallIcon)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
                Text(text)
                    .font(theme.snippet)
                    .foregroundStyle(theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let footnote {
                Text(footnote)
                    .font(theme.caption)
                    .foregroundStyle(footnoteIsError ? theme.textWarning : theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: theme.tokens.space5) { actions }
                .font(theme.bodyStrong)
                .foregroundStyle(theme.textLink)
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.vertical, theme.tokens.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: theme.tokens.radiusLG).fill(theme.sunken))
        .padding(.horizontal, theme.gutter)
        .padding(.vertical, theme.tokens.space2)
        .accessibilityElement(children: .contain)
    }
}

struct ArchiveSuggestionCard: View {
    let model: ArchiveSuggestionModel
    let suggestion: ArchiveSuggestionModel.Suggestion

    var body: some View {
        SuggestionCard(symbol: "archivebox", text: suggestion.text, footnote: "Archived mail stays in Done and search.") {
            Button(suggestion.confirmTitle) { Task { await model.confirm() } }
                .frame(minHeight: 44)
                .accessibilityIdentifier("inbox.archiveSuggestion.confirm")
            Button("Not now") { Task { await model.notNow() } }
                .frame(minHeight: 44)
            Button("Close", systemImage: "xmark") { model.dismiss() }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Inbox cleanup suggestion")
        .accessibilityIdentifier("inbox.archiveSuggestion")
    }
}

struct LearnedSuggestionCard: View {
    let center: LearnedBehaviourCenter
    let suggestion: LearnedSuggestion

    var body: some View {
        SuggestionCard(symbol: "lightbulb", text: suggestion.text,
                       footnote: center.errorMessage ?? "Learned on this iPhone from what you do.",
                       footnoteIsError: center.errorMessage != nil) {
            Button(suggestion.actionTitle) { Task { await center.accept(suggestion) } }
                .frame(minHeight: 44)
            Button("Not now") { Task { await center.notNow(suggestion) } }
                .frame(minHeight: 44)
        }
        .accessibilityLabel("Suggestion from what you do")
        .accessibilityIdentifier("inbox.learnedSuggestion")
    }
}

/// One quiet line under the top bar for work in flight: sending, changes waiting to reach Gmail, the first sync.
struct PhoneStatusLine: View {
    let status: StatusModel
    @Environment(\.touch) private var theme

    var body: some View {
        if let line = Self.line(status) {
            HStack(spacing: theme.tokens.space2) {
                ProgressView().controlSize(.mini)
                Text(line)
                    .font(theme.caption)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, theme.tokens.space1)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("inbox.statusLine")
        }
    }

    static func line(_ status: StatusModel) -> String? {
        if let sending = status.sendingLine { return sending }
        if let preparing = status.preparingLine { return preparing }
        if let pending = status.pendingLine { return pending }
        if let shown = status.shownSync, case .online(syncing: true, lastSyncAt: _) = shown.state {
            return status.syncText(now: Date())
        }
        return nil
    }
}
