import MailActions
import MailFeatures
import MailModel
import SwiftUI

struct SplitPickerSheet: View {
    let phone: PhoneMail
    let threads: [ThreadKey]
    @Environment(\.touch) private var theme

    var body: some View {
        let choices = self.choices
        let splits = AddToSplit.targets(state?.splits ?? [])
        VStack(spacing: 0) {
            TriageSheetHeader(title: "Add to split") { phone.dismiss(.splitPicker) }
            ScrollView {
                VStack(alignment: .leading, spacing: theme.tokens.space5) {
                    if choices.isEmpty {
                        Text("Nothing here to make a split from.")
                            .font(theme.snippet)
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, theme.tokens.space5)
                    }
                    ForEach(choices, id: \.fragment) { choice in
                        VStack(alignment: .leading, spacing: theme.tokens.space2) {
                            Text(choice.title.prefix(1).uppercased() + choice.title.dropFirst())
                                .font(theme.caption)
                                .foregroundStyle(theme.textSecondary)
                                .padding(.horizontal, theme.tokens.space2)
                            VStack(spacing: 0) {
                                ForEach(splits) { split in
                                    TriageSheetRow(title: split.name, symbol: "rectangle.split.3x1") {
                                        add(choice, to: split.id)
                                    }
                                    .disabled(!AddToSplit.canAddSafely(to: split))
                                    TriageSheetDivider()
                                }
                                TriageSheetRow(title: "New split", symbol: "plus") { add(choice, to: nil) }
                            }
                            .cardSurface()
                        }
                    }
                }
                .padding(.horizontal, theme.tokens.space4)
                .padding(.bottom, theme.tokens.space6)
            }
        }
        .accessibilityIdentifier("triage.splitPicker")
    }

    private var state: AccountState? {
        threads.first.flatMap { key in phone.router.accounts.first { $0.id == key.account } }
    }

    private var choices: [SplitRuleChoice] {
        guard let key = threads.first, let row = phone.threadRow(key) else { return [] }
        let names = row.userLabelIDs.compactMap { id in
            state?.labels.first { $0.id == id && $0.kind == .user && !$0.isHidden }?.displayName
        }
        return AddToSplit.choices(sender: row.participants.first { !$0.isMe }?.email, recipient: nil,
                                  subject: row.subject, labels: names)
    }

    private func add(_ choice: SplitRuleChoice, to split: SplitKey?) {
        guard let account = threads.first?.account,
              let handler = phone.environment.actions.superhumanCore else { return }
        phone.dismiss(.splitPicker)
        phone.endSelecting()
        Task { await handler.addToSplit(choice, into: split, account: account) }
    }
}
