import MailActions
import MailFeatures
import MailTheme
import SwiftUI

struct SelectAllCheckbox: View {
    let list: ThreadListModel
    let descriptors: [ActionDescriptor]
    @Environment(\.theme) private var theme
    @Environment(\.selectAllTipPinned) private var tipPinned

    var body: some View {
        // With nothing checked the box is hidden; skipping `headerCheck` then keeps this body off the list's rows
        let check: SelectionHeaderCheck = list.checkedCount == 0 ? .hidden : list.headerCheck
        if check == .hidden {
            Color.clear
                .frame(width: ShellMetrics.toolbarControlHeight, height: ShellMetrics.toolbarControlHeight)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            let rows = SelectAllShortcuts.tipRows(descriptors)
            Toggle(sources: Self.sources(check, list: list), isOn: \.self) {
                Text(check == .all ? "Clear selection" : "Select all")
            }
            .labelsHidden()
            .ohCheckboxToggleStyle()
            .frame(width: ShellMetrics.toolbarControlHeight, height: ShellMetrics.toolbarControlHeight)
            .shortcutTip(SelectAllShortcuts.tip(descriptors), alignment: .leading, pinned: tipPinned)
            .help(Self.helpText(check == .all, rows))
            .accessibilityLabel(check == .all ? "Clear selection" : "Select all")
            .accessibilityValue(Self.checkedPhrase(list) ?? "")
            .accessibilityHint(Self.spokenHint(rows))
            .accessibilityIdentifier("toolbar.selectAll")
        }
    }

    /// One source per state the box shows: checked and unchecked while only some rows are checked, so the system box
    /// draws its mixed dash. Clicking sets every source to the same value: on checks every row, off clears them.
    static func sources(_ check: SelectionHeaderCheck, list: ThreadListModel) -> [Binding<Bool>] {
        let states = check == .all ? [true] : [true, false]
        return states.map { state in
            Binding(get: { state }, set: { on in if on { list.checkAll() } else { list.clearChecks() } })
        }
    }

    /// The real count of checked conversations, and the place's total while some of it has not loaded.
    public static func checkedPhrase(_ list: ThreadListModel) -> String? {
        let count = list.checkedCount
        guard count > 0 else { return nil }
        guard list.hasUnloadedConversations else { return "\(count.formatted()) checked" }
        return "\(count.formatted()) of \(list.conversationTotal.formatted()) checked"
    }

    static func helpText(_ allChecked: Bool, _ rows: [SelectAllShortcuts.TipRow]) -> String {
        let title = allChecked ? "Clear selection" : "Select all"
        return ([title] + rows.map { "\($0.title)  \($0.keycaps.joined())" }).joined(separator: "\n")
    }

    static func spokenHint(_ rows: [SelectAllShortcuts.TipRow]) -> String {
        rows.map { "\($0.title): \(SelectAllShortcuts.spoken($0.keycaps))" }.joined(separator: ". ")
    }
}

extension EnvironmentValues {
    @Entry public var selectAllTipPinned = false
}

struct ToastKeycapRow: View {
    let keycaps: [String]
    @Environment(\.theme) private var theme

    var body: some View {
        let toast = theme.component.toast
        HStack(spacing: theme.space2) {
            ForEach(Array(keycaps.enumerated()), id: \.offset) { _, cap in
                Text(cap)
                    .font(theme.typeKeycap.swiftUIFont)
                    .foregroundStyle(toast.keycapText.color)
                    .padding(.horizontal, theme.space2)
                    .frame(minWidth: theme.component.keycap.minWidth, minHeight: theme.component.keycap.height)
                    .background(RoundedRectangle(cornerRadius: theme.component.keycap.radius).fill(toast.keycapBg.color))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Offered once every loaded row is checked while the place holds more: checks all of them, loading the rest first.
struct CheckEverythingOffer: View {
    let list: ThreadListModel
    let count: Int
    @Environment(\.theme) private var theme

    var body: some View {
        let toast = theme.component.toast
        let checking = list.checkingEverything
        HStack(spacing: theme.space5) {
            if checking {
                SelectingSpinner(color: toast.text.color)
            }
            Text(checking ? "Selecting \(count.formatted())…" : SelectAllCheckbox.checkedPhrase(list) ?? "")
                .font(theme.typeBody.swiftUIFont)
                .lineLimit(1)
            if !checking {
                Button { list.checkEverything() } label: {
                    Text(Self.title(count)).font(theme.typeBodyStrong.swiftUIFont)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("selection.checkEverything")
            }
        }
        .foregroundStyle(toast.text.color)
        .padding(.horizontal, theme.space5)
        .frame(minHeight: toast.height)
        .background(RoundedRectangle(cornerRadius: toast.radius).fill(toast.bg.color))
        .themeShadow(theme.shadow2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("selection.checkEverythingOffer")
    }

    static func title(_ count: Int) -> String { "Select all \(count.formatted())" }

    static func shows(router: AppRouter) -> CheckEverythingOffer? {
        guard let list = router.active?.list, list.checkedCount > 0, router.mode == .list,
              ShellSurface(router: router).isMail else { return nil }
        if list.checkingEverything, let request = list.checkEverythingRequest {
            return CheckEverythingOffer(list: list, count: request.count)
        }
        return list.checkEverythingOffer.map { CheckEverythingOffer(list: list, count: $0) }
    }
}

/// A spinner drawn in the pill's own text color: the system one keeps the window's appearance, which the inverted
/// pill does not share, and fades into it in dark mode.
private struct SelectingSpinner: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size: CGFloat = 12
    static let line: CGFloat = 1.75

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
            let turn = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
            Circle()
                .trim(from: 0, to: 0.75)
                .stroke(color, style: StrokeStyle(lineWidth: Self.line, lineCap: .round))
                .rotationEffect(.degrees(turn * 360))
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityHidden(true)
    }
}

struct CheckBeforeHint: View {
    let list: ThreadListModel
    let keycaps: [String]
    @Environment(\.theme) private var theme

    var body: some View {
        let toast = theme.component.toast
        HStack(spacing: theme.space3) {
            HStack(spacing: theme.space3) {
                Text("Select everything before this conversation? Hit")
                    .font(theme.typeBody.swiftUIFont)
                    .lineLimit(1)
                HStack(spacing: theme.space1) {
                    ToastKeycapRow(keycaps: keycaps)
                    Text("!").font(theme.typeBody.swiftUIFont)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
            Button { list.selection.checkBeforeHintDismissed = true } label: {
                Image(systemName: "xmark")
                    .font(.system(size: ShellMetrics.smallIconSize, weight: .regular))
                    .foregroundStyle(toast.textSecondary.color)
                    .frame(width: toast.closeSize, height: toast.closeSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .foregroundStyle(toast.text.color)
        .padding(.leading, theme.space5)
        .padding(.trailing, theme.space3)
        .frame(minHeight: toast.height)
        .background(RoundedRectangle(cornerRadius: toast.radius).fill(toast.bg.color))
        .themeShadow(theme.shadow2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("selection.checkBeforeHint")
        .onAppear { AccessibilityNotification.Announcement(spoken).post() }
    }

    var spoken: String {
        "Select everything before this conversation? Press \(SelectAllShortcuts.spoken(keycaps))."
    }

    /// Only over the account's mail list on screen: not over a conversation, All Inboxes, or the Calendar, which is
    /// drawn over the mail column while the list and its checks stay behind it.
    /// `offersCheckBefore` reads every row, so it is evaluated only after the cheap checks pass.
    static func applies(mode: AppRouter.Mode, isMail: Bool, offersCheckBefore: @autoclosure () -> Bool) -> Bool {
        mode == .list && isMail && offersCheckBefore()
    }

    static func shows(router: AppRouter) -> CheckBeforeHint? {
        // With nothing checked there is nothing to offer, and the hint stays off the list's rows
        guard let list = router.active?.list, list.checkedCount > 0,
              applies(mode: router.mode, isMail: ShellSurface(router: router).isMail,
                      offersCheckBefore: list.offersCheckBefore) else { return nil }
        let keycaps = SelectAllShortcuts.keycaps(for: SelectAllShortcuts.commandA, in: router.environment.actions.descriptors)
        return keycaps.isEmpty ? nil : CheckBeforeHint(list: list, keycaps: keycaps)
    }
}
