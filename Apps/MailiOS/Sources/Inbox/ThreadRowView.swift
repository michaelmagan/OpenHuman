import MailFeatures
import MailModel
import SwiftUI

struct ThreadRowView: View, Equatable {
    let row: ThreadRow
    let chips: [ThreadRowChip]
    let location: MailLocation
    let formatting: ThreadRowFormatting
    /// Shows a check circle in place of the unread dot while rows are picked
    var isSelecting = false
    var isChecked = false
    /// The account's name on a row of All Inboxes
    var accountName: String?
    @ScaledMetric(relativeTo: .body) private var dotSize: CGFloat = 9
    @Environment(\.touch) private var theme
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled

    nonisolated static func == (lhs: ThreadRowView, rhs: ThreadRowView) -> Bool {
        lhs.row == rhs.row && lhs.chips == rhs.chips && lhs.location == rhs.location
            && lhs.isSelecting == rhs.isSelecting && lhs.isChecked == rhs.isChecked && lhs.accountName == rhs.accountName
            && lhs.formatting.calendar == rhs.formatting.calendar
            && lhs.formatting.locale == rhs.formatting.locale
    }

    var body: some View {
        let now = Date()
        let date = formatting.dateColumn(row, location: location, now: now)
        let subject = formatting.subject(row)
        HStack(alignment: .top, spacing: 0) {
            Group {
                if isSelecting {
                    SelectCheck(isChecked: isChecked)
                } else {
                    Circle()
                        .fill(row.isUnread ? theme.unreadDot : .clear)
                        .frame(width: dotSize, height: dotSize)
                }
            }
            .frame(width: theme.gutter + theme.tokens.space1)
            .padding(.top, theme.tokens.space3)
            VStack(alignment: .leading, spacing: theme.tokens.space1) {
                HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space2) {
                    senderLine
                        .lineLimit(1)
                    Spacer(minLength: theme.tokens.space2)
                    HStack(spacing: theme.tokens.space1) {
                        ForEach(glyphs, id: \.self) { glyph in
                            Image(systemName: glyph.symbol)
                                .font(theme.caption)
                                .foregroundStyle(theme.textTertiary)
                                .accessibilityHidden(true)
                        }
                        Text(date.text)
                            .font(theme.date)
                            .foregroundStyle(date.isUpcoming ? theme.textWarning
                                             : (row.isUnread ? theme.tokens.component.row.dateUnread.color
                                                : theme.tokens.component.row.date.color))
                    }
                    .fixedSize()
                }
                Text(subject ?? "(no subject)")
                    .font(row.isUnread ? theme.subject.weight(.medium) : theme.subject)
                    .foregroundStyle(subject == nil ? theme.textTertiary : theme.tokens.component.row.subject.color)
                    .lineLimit(1)
                Text(formatting.snippet(row))
                    .font(theme.snippet)
                    .foregroundStyle(theme.tokens.component.row.snippet.color)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if !chips.isEmpty || accountName != nil || scheduledBadge {
                    HStack(spacing: theme.tokens.space2) {
                        if let accountName {
                            Text(accountName)
                                .font(theme.chip)
                                .foregroundStyle(theme.textSecondary)
                                .lineLimit(1)
                                .padding(.horizontal, theme.tokens.space2)
                                .padding(.vertical, 2)
                                .overlay(Capsule().strokeBorder(theme.hairline, lineWidth: theme.tokens.borderWidthHairline))
                        }
                        if scheduledBadge {
                            Text("Scheduled")
                                .font(theme.chip)
                                .foregroundStyle(theme.textWarning)
                                .padding(.horizontal, theme.tokens.space2)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(theme.warningSubtle))
                        }
                        if !chips.isEmpty { ChipRow(chips: chips) }
                    }
                    .padding(.top, theme.tokens.space1)
                }
            }
        }
        .padding(.trailing, theme.gutter)
        .padding(.vertical, theme.tokens.space3)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.hairline)
                .frame(height: theme.tokens.borderWidthHairline)
                .padding(.leading, theme.gutter + theme.tokens.space1)
        }
        .contentShape(Rectangle())
        .modifier(RowAccessibilityModifier(enabled: voiceOverEnabled || switchControlEnabled,
                                           text: { accessibilityText(now: now) }))
    }

    private var scheduledBadge: Bool { row.scheduledSendAt != nil && location != .system(.scheduled) }

    /// Small marks next to the date: attachment and a coming reminder. Reminders shows the due time in the date
    /// column instead of the bell.
    private var glyphs: [RowGlyph] {
        var marks: [RowGlyph] = []
        if row.attachmentCount > 0 { marks.append(RowGlyph(symbol: "paperclip", words: "Has attachment")) }
        let inReminders = location == .system(.reminders) || location == .system(.snoozed)
        if !inReminders, let due = ThreadRowFormatting.reminderDue(row), due > Date() {
            marks.append(RowGlyph(symbol: ThreadRowIndicator.reminder.symbol, words: "Reminder set"))
        }
        return marks
    }

    private func accessibilityText(now: Date) -> String {
        var parts = [formatting.accessibilityLabel(row, chips: chips, location: location, now: now)]
        parts += glyphs.map(\.words)
        if scheduledBadge { parts.append("Scheduled to send") }
        if let accountName { parts.append(accountName) }
        if isSelecting { parts.append(isChecked ? "Selected" : "Not selected") }
        return parts.joined(separator: ", ")
    }

    private var senderLine: Text {
        let sender = formatting.sender(row)
        let name = Text(sender.name.isEmpty ? "(no sender)" : sender.name)
            .font(row.isUnread ? theme.senderUnread : theme.sender)
            .foregroundStyle(theme.tokens.component.row.sender.color)
        let count = Text(sender.count.map { " \($0)" } ?? "")
            .font(theme.snippet)
            .foregroundStyle(theme.textTertiary)
        let draft = Text(formatting.showsDraftPrefix(row, location: location) ? ", Draft" : "")
            .font(theme.sender)
            .foregroundStyle(theme.tokens.component.row.draft.color)
        return Text("\(name)\(count)\(draft)")
    }
}

struct RowGlyph: Hashable {
    let symbol: String
    let words: String
}

struct ChipRow: View {
    let chips: [ThreadRowChip]
    @Environment(\.touch) private var theme

    var body: some View {
        HStack(spacing: theme.tokens.space2) {
            ForEach(chips.indices, id: \.self) { index in
                let chip = chips[index]
                let tint = tint(chip)
                Text(chip.title)
                    .font(theme.chip)
                    .foregroundStyle(tint ?? theme.tokens.component.row.chipText.color)
                    .lineLimit(1)
                    .padding(.horizontal, theme.tokens.space2)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: theme.tokens.component.row.chipRadius)
                        .fill(tint.map { $0.opacity(0.18) } ?? theme.tokens.component.row.chipBg.color))
                    .opacity(chip.isQuiet ? 0.75 : 1)
            }
        }
    }

    private func tint(_ chip: ThreadRowChip) -> Color? {
        switch chip.kind {
        case .important: theme.textWarning
        case .vip: theme.textAI
        case .label: theme.labelColor(chip.color)
        case .returned: theme.textLink
        case .gmailImportant, .category, .overflow, .ifNoReply: nil
        }
    }
}

private struct RowAccessibilityModifier: ViewModifier {
    let enabled: Bool
    /// Built only when VoiceOver or Switch Control reads the row, since composing the words costs a formatting pass
    let text: () -> String

    func body(content: Content) -> some View {
        if enabled {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(text())
        } else {
            content
                .accessibilityElement(children: .combine)
        }
    }
}
