import MailFeatures
import MailModel
import SwiftUI

/// Yes, Maybe and No as three large buttons. The chosen answer is filled.
struct RSVPButtons: View {
    let selected: CalendarResponse?
    var isEnabled = true
    var idPrefix = "event.rsvp"
    let choose: (CalendarResponse) -> Void
    @Environment(\.touch) private var theme

    static func spoken(_ response: CalendarResponse) -> String {
        switch response {
        case .accepted: String(localized: "Yes, I'll attend")
        case .declined: String(localized: "No, I won't attend")
        case .tentative: String(localized: "Maybe")
        case .needsAction: String(localized: "Not answered")
        }
    }

    var body: some View {
        HStack(spacing: theme.tokens.space2) {
            ForEach(CalendarCardMode.rsvpOrder, id: \.self) { response in
                let chosen = selected == response
                Button { choose(response) } label: {
                    Text(response.title)
                        .font(chosen ? theme.bodyStrong : theme.body)
                        .foregroundStyle(chosen ? theme.onAccent : theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Capsule().fill(chosen ? theme.accent : theme.sunken))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled)
                .opacity(isEnabled ? 1 : 0.5)
                .accessibilityLabel(Self.spoken(response))
                .accessibilityAddTraits(chosen ? .isSelected : [])
                .accessibilityIdentifier("\(idPrefix).\(response.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
    }
}
