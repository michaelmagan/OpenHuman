import MailActions
import MailFeatures
import MailModel
import SwiftUI

/// Searchable list of everything that can be done to the conversation, or to the mailbox when there is none.
struct ActionsSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ActionsContent(model: phone.environment.actions.palette, run: run)
            .onAppear {
                let context = thread.map { phone.context(for: $0) } ?? phone.router.contentContext()
                phone.environment.actions.palette.open(host: phone.router, context: context)
            }
            .onDisappear { phone.environment.actions.palette.close() }
    }

    // Why: an action that opens a picker presents it from the sheet host once this sheet is gone
    private func run(_ row: CommandPaletteModel.Row) {
        dismiss()
        phone.environment.actions.palette.perform(row.action)
    }
}

private struct ActionsContent: View {
    @Bindable var model: CommandPaletteModel
    let run: (CommandPaletteModel.Row) -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        PickerChrome(title: "Actions", onClose: { model.close() }) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                        if index == 0 || model.rows[index - 1].group != row.group {
                            Text(row.group.rawValue)
                                .font(theme.chip)
                                .textCase(.uppercase)
                                .foregroundStyle(theme.textTertiary)
                                .padding(.horizontal, theme.gutter)
                                .padding(.top, theme.tokens.space4)
                                .padding(.bottom, theme.tokens.space1)
                                .accessibilityAddTraits(.isHeader)
                        }
                        Button { run(row) } label: {
                            Text(row.title)
                                .font(theme.body)
                                .foregroundStyle(row.isDestructive ? theme.textDanger : theme.textPrimary)
                                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                                .padding(.horizontal, theme.gutter)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if model.rows.isEmpty {
                        Text(model.query.isEmpty ? "Type to find an action" : "Nothing matches")
                            .font(theme.body)
                            .foregroundStyle(theme.textSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, theme.tokens.space8)
                    }
                }
                .padding(.bottom, theme.tokens.space8)
            }
            .scrollDismissesKeyboard(.interactively)
            .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text("Search actions"))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }    }
}
