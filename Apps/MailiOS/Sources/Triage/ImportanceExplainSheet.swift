import MailFeatures
import MailModel
import SwiftUI

struct ImportanceExplainSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey
    @State private var explanation: ImportanceExplanation?
    @State private var failed = false
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(spacing: 0) {
            TriageSheetHeader(title: "Why is this here") { phone.dismiss(.importanceExplain) }
            VStack(alignment: .leading, spacing: theme.tokens.space4) {
                if let explanation {
                    detail(explanation)
                } else if failed {
                    Text("Couldn't work out why this conversation is here.")
                        .font(theme.body)
                        .foregroundStyle(theme.textSecondary)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, theme.tokens.space6)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, theme.tokens.space5)
        }
        .task(id: thread) { await load() }
        .accessibilityIdentifier("triage.importanceExplain")
    }

    @ViewBuilder
    private func detail(_ explanation: ImportanceExplanation) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            Text(explanation.placement)
                .font(theme.title)
                .foregroundStyle(theme.textPrimary)
            Text(explanation.reason)
                .font(theme.body)
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if explanation.gmailDisagrees {
            Text("Gmail marks it important, but your rules say otherwise.")
                .font(theme.snippet)
                .foregroundStyle(theme.textTertiary)
        }
        if explanation.ruleID != nil {
            Text("A rule decided this. Change it in Settings, Importance.")
                .font(theme.snippet)
                .foregroundStyle(theme.textTertiary)
        }
    }

    private func load() async {
        explanation = nil
        failed = false
        guard let port = phone.environment.importance else {
            failed = true
            return
        }
        do { explanation = try await port.explain(thread) } catch { failed = true }
    }
}
