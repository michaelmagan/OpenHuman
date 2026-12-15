import MailFeatures
import MailModel
import SwiftUI

/// The rows of All Inboxes: every account's inbox merged by date, each row naming its account.
struct UnifiedInboxRows: View {
    let phone: PhoneMail
    let model: AllInboxesModel
    @Environment(\.touch) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let selecting = phone.triage.isSelecting
        if let text = model.emptyText {
            VStack(spacing: theme.tokens.space3) {
                Image(systemName: model.failedAccounts.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.system(.largeTitle, weight: .light))
                    .foregroundStyle(model.failedAccounts.isEmpty ? theme.textSuccess : theme.textWarning)
                    .accessibilityHidden(true)
                Text(text)
                    .font(theme.headline)
                    .foregroundStyle(theme.textPrimary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, theme.tokens.space8)
            .padding(.top, 140)
            .accessibilityElement(children: .combine)
        } else if model.isLoading, model.rows.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 140)
        }
        ForEach(model.rows) { entry in
            SwipeRow(phone: phone, row: entry.thread) {
                ThreadRowView(row: entry.thread, chips: [], location: .system(.inbox), formatting: phone.formatting,
                              isSelecting: selecting, isChecked: selecting && phone.isChecked(entry.id),
                              accountName: entry.account)
            }
            .transition(reduceMotion ? AnyTransition.opacity
                        : .asymmetric(insertion: .opacity, removal: .move(edge: .leading).combined(with: .opacity)))
        }
    }
}
