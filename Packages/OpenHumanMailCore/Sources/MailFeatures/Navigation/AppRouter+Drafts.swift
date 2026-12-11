import Foundation
import MailModel

extension AppRouter {
    public static func resumesDrafts(_ location: MailLocation?) -> Bool {
        location == .system(.drafts) || location == .system(.scheduled)
    }

    public func openRow(_ key: ThreadKey) {
        guard let active, Self.resumesDrafts(active.location), let compose = environment.composeIfStarted else {
            open(key)
            return
        }
        active.list?.setCursor(key)
        let resuming = compose.resumeDraft(in: key, scheduledFirst: active.location == .system(.scheduled))
        let data = environment.data
        Task { [weak self] in
            guard await resuming.value == nil else { return }
            // Why: the reader leaves drafts out, so a conversation of drafts only would open empty
            let detail = await ComposeManager.first(data.threadDetail(key)) ?? nil
            guard let self else { return }
            guard let detail, !detail.messages.isEmpty else {
                self.environment.notices.post(String(localized: "This conversation has no draft any more"), style: .info,
                                              duration: NoticeCenter.infoDuration)
                return
            }
            self.open(key)
        }
        setNeedsPersist()
    }

    func opensDraftRow(_ state: AccountState) -> Bool {
        guard state === active, Self.resumesDrafts(state.location), environment.composeIfStarted != nil,
              let cursor = state.list?.cursor else { return false }
        openRow(cursor)
        return true
    }
}
