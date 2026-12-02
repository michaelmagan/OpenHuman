import Foundation
import MailModel

struct PendingThreadDiscard {
    let threads: [ThreadKey]
    let sessions: [ComposeSession]
    let restore: @MainActor () -> Void
}

extension ComposeManager {
    // Delete in Drafts: the rows leave at once and the drafts go after the same window as a composer's Discard
    @discardableResult
    func deleteDrafts(in threads: [ThreadKey], applyLocally: () -> @MainActor () -> Void) -> Task<Void, Never> {
        let docked = sessions.filter { session in
            session.isOpen && threads.contains { session.placement == .docked($0) }
        }
        for session in docked {
            hide(session)
            session.stopObserving()
        }
        let restore = applyLocally()
        let id = UUID()
        pendingThreadDiscards[id] = PendingThreadDiscard(threads: threads, sessions: docked, restore: restore)
        let title: LocalizedStringResource = threads.count == 1 ? "Deleted draft" : "Deleted \(threads.count) drafts"
        push(title, .deleteDrafts(batch: id), expiresAt: Date().addingTimeInterval(NoticeCenter.seconds(timing.discardWindow)),
             threads: threads)
        let timing = self.timing
        let task = Task { [weak self] in
            try? await timing.sleep(timing.discardWindow)
            await self?.finishDeletingDrafts(id)
        }
        track(task)
        return task
    }

    func finishDeletingDrafts(_ id: UUID) async {
        guard let pending = pendingThreadDiscards.removeValue(forKey: id) else { return }
        for session in pending.sessions {
            await session.settle()
            session.expectsDraftGone = true
        }
        guard let commands = environment.commands else { return }
        do {
            try await commands.discardDrafts(in: pending.threads)
        } catch MailPortError.notFound(_) {
            // Deleted elsewhere already: nothing to bring back
        } catch {
            pending.restore()
            for session in pending.sessions { reopen(session) }
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            environment.notices.post(String(localized: "Couldn't delete the draft. \(detail)"), style: .error)
            return
        }
        for key in pending.sessions.compactMap(\.draftKey) { recovery.remove(key) }
    }

    func undoDeletingDrafts(_ id: UUID) {
        guard let pending = pendingThreadDiscards.removeValue(forKey: id) else { return }
        pending.restore()
        for session in pending.sessions { reopen(session) }
    }
}
