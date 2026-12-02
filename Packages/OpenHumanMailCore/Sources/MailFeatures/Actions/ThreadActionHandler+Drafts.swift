import Foundation
import MailActions
import MailModel

extension ThreadActionHandler {
    func keepDraft(of thread: ThreadKey) {
        guard let environment, let compose = environment.composeIfStarted,
              let session = compose.sessions.first(where: { $0.isOpen && $0.placement == .docked(thread) }),
              session.hasUserEdits || session.resumed else { return }
        Task { _ = await session.save() }
        environment.notices.post(String(localized: "Your draft stays in Drafts"), style: .info,
                                 duration: NoticeCenter.infoDuration)
    }

    func deleteDrafts(_ targets: [ThreadKey], _ request: ActionRequest) -> ActionPerformance {
        guard let environment, environment.commands != nil else {
            feedback.refuse(request.id, .unavailable(ActionCatalog.descriptor(request.id)?.title ?? "This action"))
            return .done
        }
        guard !targets.isEmpty else { return .notHandled }
        environment.compose.deleteDrafts(in: targets) {
            applyLocally(.trash(targets), request, advances: true).restore
        }
        return .done
    }
}
