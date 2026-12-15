import MailFeatures
import MailModel
import OpenHumanCore
import SwiftUI

/// Asks the question behind a rule that would cover a whole common domain (block, always or never important).
/// `PhoneDomainRuleAsker.shared.ask` is the function to install as `SystemPlatform.confirmDomainWideRule`.
@MainActor @Observable
final class PhoneDomainRuleAsker {
    static let shared = PhoneDomainRuleAsker()

    private(set) var pending: DomainWideRuleConfirmation?
    @ObservationIgnored private var continuation: CheckedContinuation<DomainWideRuleChoice, Never>?

    func ask(_ question: DomainWideRuleConfirmation) async -> DomainWideRuleChoice {
        guard let phone = PhoneFeatureHooks.activePhone,
              let thread = phone.triage.lastThread ?? phone.reader?.thread ?? phone.list?.cursor else { return .cancel }
        resolve(.cancel)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            pending = question
            phone.present(.domainRuleConfirm(thread))
        }
    }

    func resolve(_ choice: DomainWideRuleChoice) {
        let waiting = continuation
        continuation = nil
        pending = nil
        waiting?.resume(returning: choice)
    }
}

struct DomainRuleConfirmSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey
    @Environment(\.touch) private var theme

    private var asker: PhoneDomainRuleAsker { .shared }

    var body: some View {
        VStack(spacing: 0) {
            TriageSheetHeader(title: asker.pending?.title ?? "Block domain") { choose(.cancel) }
            if let question = asker.pending {
                VStack(alignment: .leading, spacing: theme.tokens.space4) {
                    Text(question.message)
                        .font(theme.body)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 0) {
                        ForEach(Array(question.choices.enumerated()), id: \.element) { index, choice in
                            TriageSheetRow(title: question.buttonTitle(choice),
                                           isDestructive: choice == .entireDomain && question.effect == .block) {
                                choose(choice)
                            }
                            if index < question.choices.count - 1 { TriageSheetDivider() }
                        }
                    }
                    .cardSurface()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, theme.tokens.space5)
            } else {
                Spacer()
            }
        }
        // Why: a swipe-down is a Cancel, so the action waiting on the answer never hangs
        .onDisappear { asker.resolve(.cancel) }
        .accessibilityIdentifier("triage.domainRule")
    }

    private func choose(_ choice: DomainWideRuleChoice) {
        asker.resolve(choice)
        phone.dismiss(.domainRuleConfirm)
    }
}
