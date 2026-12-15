import MailActions
import MailFeatures
import MailModel
import SwiftUI

struct SelectCheck: View {
    let isChecked: Bool
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 24
    @Environment(\.touch) private var theme

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(isChecked ? theme.accent : theme.textTertiary, lineWidth: 1.5)
                .background(Circle().fill(isChecked ? theme.accent : .clear))
            if isChecked {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.5, weight: .bold))
                    .foregroundStyle(theme.onAccent)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Replaces the inbox top bar while rows are being picked.
struct SelectTopBar: View {
    let phone: PhoneMail
    @Environment(\.touch) private var theme

    var body: some View {
        let checked = phone.checkedKeys.count
        let all = checked > 0 && checked == phone.shownRows.count
        HStack(spacing: theme.tokens.space3) {
            Button("Cancel") { phone.endSelecting() }
                .font(theme.body)
                .foregroundStyle(theme.textLink)
                .frame(minHeight: 44)
                .accessibilityIdentifier("select.cancel")
            Spacer(minLength: 0)
            Text(checked == 0 ? "Select conversations" : "\(checked) selected")
                .font(theme.headline)
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(all ? "Deselect all" : "Select all") {
                if all { phone.clearChecks() } else { phone.checkAll() }
            }
            .font(theme.body)
            .foregroundStyle(theme.textLink)
            .frame(minHeight: 44)
            .accessibilityIdentifier("select.all")
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.top, theme.tokens.space1)
        .padding(.bottom, theme.tokens.space2)
        .topBarBackground(theme.window)
    }
}

/// Takes the place of the split strip and avatar in the bottom chrome while rows are picked: the actions that apply to every checked row.
struct SelectBulkBar: View {
    let phone: PhoneMail
    @Environment(\.touch) private var theme

    var body: some View {
        let keys = phone.checkedKeys
        let empty = keys.isEmpty
        HStack(spacing: 0) {
            if AppRouter.resumesDrafts(phone.active?.location) {
                draftsActions(keys)
            } else {
                barButton("Done", "checkmark", .markDone, keys)
                barButton("Label", "tag", .label, keys)
                barButton("Move", "folder", .move, keys)
                barButton("Trash", "trash", .trash, keys)
                barButton(phone.triageContext(for: keys).targets.anyUnread ? "Read" : "Unread", "envelope.open",
                          .toggleRead, keys)
            }
            Menu {
                RowMenuContent(phone: phone, keys: keys)
            } label: {
                barLabel("More", "ellipsis.circle")
            }
            .disabled(empty)
            .accessibilityIdentifier("select.more")
        }
        .padding(.horizontal, theme.tokens.space2)
        .background(Capsule().fill(theme.pill))
        .overlay(Capsule().strokeBorder(theme.elevatedBorder, lineWidth: theme.tokens.borderWidthHairline))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Actions for the selected conversations")
    }

    @ViewBuilder
    private func draftsActions(_ keys: [ThreadKey]) -> some View {
        if phone.active?.location == .system(.drafts) { barButton("Send", "paperplane", .sendDrafts, keys) }
        barButton("Delete", "trash", .trash, keys)
    }

    private func barButton(_ title: String, _ symbol: String, _ id: ActionID, _ keys: [ThreadKey]) -> some View {
        let enabled = !keys.isEmpty && phone.availability(of: id, for: keys).isEnabled
        return Button {
            phone.runTriage(id, on: keys, source: .toolbar)
            if id != .label, id != .move { phone.endSelecting() }
        } label: {
            barLabel(title, symbol)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier("select.\(id.rawValue)")
    }

    private func barLabel(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol)
                .font(theme.icon)
            Text(title)
                .font(theme.chip)
                .lineLimit(1)
        }
        .foregroundStyle(theme.textPrimary)
        .frame(maxWidth: .infinity, minHeight: 52)
        .contentShape(Rectangle())
    }
}
