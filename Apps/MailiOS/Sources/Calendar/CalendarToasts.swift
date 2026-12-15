import MailFeatures
import SwiftUI

/// The notices (a held write with its Undo, a failed save) over a sheet or full-screen screen. The shell's own
/// toasts sit under every presentation, so a calendar screen that holds a write shows them itself.
struct CalendarToasts: ViewModifier {
    let phone: PhoneMail
    @Environment(\.touch) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            VStack(spacing: theme.tokens.component.toast.gap) {
                ForEach(phone.notices.toasts) { toast in
                    ToastPill(toast: toast) { phone.activate(toast) }
                        .transition(reduceMotion ? AnyTransition.opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.horizontal, theme.tokens.space4)
            .padding(.bottom, theme.tokens.space3)
            .animation(.snappy(duration: 0.25), value: phone.notices.toasts.map(\.id))
        }
    }
}

extension View {
    func calendarToasts(_ phone: PhoneMail) -> some View { modifier(CalendarToasts(phone: phone)) }
}
