import MailActions
import MailFeatures
import MailModel

/// Presents what the action registry hands to the shell beyond its own pickers: web pages and new messages.
/// Installed as the overlay center's fallback, so actions that open an unsubscribe page or a mailto draft are offered.
@MainActor
final class PhoneActionPresenter: ActionPresenting {
    private(set) weak var phone: PhoneMail?

    init(phone: PhoneMail) {
        self.phone = phone
    }

    func canPresent(_ kind: ActionPresentation.Kind) -> Bool {
        kind == .openURL || kind == .compose
    }

    func present(_ presentation: ActionPresentation) {
        switch presentation {
        case .openURL(let url): phone?.openExternal(url)
        case .compose(let request): _ = phone?.compose.open(request)
        default: break
        }
    }
}

extension TriageState {
    func install(on phone: PhoneMail) {
        guard presenter?.phone !== phone else { return }
        let presenter = PhoneActionPresenter(phone: phone)
        self.presenter = presenter
        phone.environment.overlays.fallback = presenter
    }
}
