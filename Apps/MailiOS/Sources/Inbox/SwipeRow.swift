import MailActions
import MailFeatures
import MailModel
import SwiftUI
import UIKit

struct SwipeRow<Content: View>: View {
    let phone: PhoneMail
    let row: ThreadRow
    @ViewBuilder let content: Content

    @State private var offset: CGFloat = 0
    @State private var width: CGFloat = 390
    @Environment(\.touch) private var theme

    static var commitFraction: CGFloat { 0.3 }

    private var preferences: SwipePreferences { .shared }
    private var selecting: Bool { phone.triage.isSelecting }
    private var checked: Bool { selecting && phone.isChecked(row.id) }

    var body: some View {
        let shown = phone.heldSwipe.flatMap { $0.thread == row.id ? CGFloat($0.offset) : nil } ?? offset
        ZStack {
            actionPanel(offset: shown)
            content
                .background(checked ? theme.selected : theme.window)
                .offset(x: shown)
        }
        .clipped()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .gesture(HorizontalPan(onChange: changed, onEnd: ended))
        .onTapGesture {
            if selecting { phone.toggleCheck(row.id) } else { phone.openRow(row.id) }
        }
        .contextMenu {
            RowMenuContent(phone: phone, keys: phone.targets(for: row.id), offersSelect: !selecting)
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityHint(selecting ? "Selects the conversation" : "Opens the conversation")
        .accessibilityAction(named: "Done") { phone.perform(.markDone, on: row.id, source: .menu) }
        .accessibilityAction(named: "Remind me") { phone.askReminder(row.id, source: .menu) }
        .accessibilityAction(named: row.isStarred ? "Unstar" : "Star") { phone.perform(.toggleStar, on: row.id, source: .menu) }
        .accessibilityAction(named: row.isUnread ? "Mark read" : "Mark unread") {
            phone.perform(.toggleRead, on: row.id, source: .menu)
        }
        .accessibilityAction(named: "Trash") { phone.perform(.trash, on: row.id, source: .menu) }
        .accessibilityAction(named: "Select") { phone.beginSelecting(with: row.id) }
        .accessibilityIdentifier("row.\(row.id.rowID)")
    }

    @ViewBuilder
    private func actionPanel(offset: CGFloat) -> some View {
        let armed = abs(offset) >= width * Self.commitFraction
        if offset > 0 {
            panel(choice: preferences.leading, armed: armed)
                .frame(width: offset)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if offset < 0 {
            panel(choice: preferences.trailing, armed: armed)
                .frame(width: -offset)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func color(_ choice: SwipeChoice) -> Color {
        switch choice {
        case .done: theme.swipeDone
        case .remind: theme.swipeSnooze
        case .trash: theme.tokens.component.swipe.trash.color
        case .star, .read, .move: theme.accent
        }
    }

    private func label(_ choice: SwipeChoice) -> String {
        switch choice {
        case .star: row.isStarred ? "Unstar" : "Star"
        case .read: row.isUnread ? "Read" : "Unread"
        default: choice.title
        }
    }

    private func panel(choice: SwipeChoice, armed: Bool) -> some View {
        ZStack {
            Rectangle().fill(armed ? color(choice) : theme.elevated)
            VStack(spacing: theme.tokens.space1) {
                Image(systemName: choice.symbol)
                    .font(.system(.title3, weight: .bold))
                Text(label(choice))
                    .font(theme.chip)
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(armed ? theme.swipeText : theme.textSecondary)
            .padding(.horizontal, theme.tokens.space4)
        }
        .accessibilityHidden(true)
    }

    private func changed(_ translation: CGFloat) {
        guard !selecting else { return }
        if phone.heldSwipe != nil { phone.heldSwipe = nil }
        let before = abs(offset) >= width * Self.commitFraction
        offset = translation
        let after = abs(offset) >= width * Self.commitFraction
        if before != after { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }

    private func ended(_ translation: CGFloat, _ velocity: CGFloat) {
        guard !selecting else {
            offset = 0
            return
        }
        let commits = abs(translation) >= width * Self.commitFraction
            || (abs(velocity) > 1_200 && abs(translation) > 40 && velocity.sign == translation.sign)
        guard commits else {
            withAnimation(.spring(duration: 0.3)) { offset = 0 }
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        let choice = translation < 0 ? preferences.trailing : preferences.leading
        guard choice.removesRow else {
            withAnimation(.spring(duration: 0.3)) { offset = 0 }
            phone.runTriage(choice.action, on: [row.id], source: .swipe)
            return
        }
        var handled = false
        withAnimation(.easeOut(duration: 0.22)) {
            handled = phone.performTriage(choice.action, on: [row.id], source: .swipe)
            if handled { offset = translation < 0 ? -width : width }
        }
        if !handled { withAnimation(.spring(duration: 0.3)) { offset = 0 } }
    }
}

struct HorizontalPan: UIGestureRecognizerRepresentable {
    let onChange: (CGFloat) -> Void
    let onEnd: (CGFloat, CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: recognizer.view).x
        switch recognizer.state {
        case .changed:
            onChange(translation)
        case .ended, .cancelled, .failed:
            onEnd(translation, recognizer.velocity(in: recognizer.view).x)
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        // Why: only a mostly sideways pan starts a swipe, so the list keeps scrolling vertically
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y) * 1.4
        }
    }
}
