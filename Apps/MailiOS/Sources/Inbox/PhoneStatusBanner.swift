import MailFeatures
import MailModel
import OpenHumanCore
import SwiftUI

struct PhoneStatusBanner: View {
    let phone: PhoneMail
    let banner: StatusBanner
    @Environment(\.touch) private var theme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space3) {
            Image(systemName: banner.symbol)
                .font(theme.smallIcon)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(banner.message)
                .font(theme.snippet)
                .foregroundStyle(theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let title = banner.actionTitle, banner.kind == .auth, let account = banner.account {
                Button(title) { reauthorize(account) }
                    .font(theme.bodyStrong)
                    .foregroundStyle(theme.textLink)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("inbox.banner.action")
            }
        }
        .padding(.horizontal, theme.tokens.space4)
        .padding(.vertical, theme.tokens.space2)
        .frame(minHeight: 44)
        .background(RoundedRectangle(cornerRadius: theme.tokens.radiusLG).fill(background))
        .padding(.horizontal, theme.gutter)
        .padding(.vertical, theme.tokens.space2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox.banner")
    }

    private var tint: Color {
        switch banner.tone {
        case .danger: theme.textDanger
        case .warning: theme.textWarning
        case .neutral: theme.textSecondary
        }
    }

    private var background: Color {
        banner.tone == .neutral ? theme.sunken : theme.warningSubtle
    }

    private func reauthorize(_ account: AccountID) {
        guard let accounts = phone.environment.accounts else { return }
        let notices = phone.notices
        Task {
            do { try await accounts.reauthorize(account) } catch {
                notices.post("Couldn't start sign-in", style: .error)
            }
        }
    }
}
