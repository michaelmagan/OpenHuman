import Foundation
import MailModel

struct PendingThreadDiscard {
    let threads: [ThreadKey]
    var sessions: [ComposeSession]
    let restore: @MainActor () -> Void
    // The drafts kept claimed from the scheduler until the delete is stored or undone
    var holds: [DraftKey] = []
    // The scheduled drafts found in these conversations; one the scheduler sent anyway is reported, not called deleted
    var scheduledDrafts: [DraftKey] = []
}

extension ComposeManager {
    // Delete in Drafts: the rows leave at once and the drafts go after the same window as a composer's Discard. Every
    // composer on one of these drafts goes with them, popped out or not, so Undo brings its text back; one left open
    // would lose its typing when its draft is deleted under it
    @discardableResult
    func deleteDrafts(in threads: [ThreadKey], applyLocally: () -> @MainActor () -> Void) -> Task<Void, Never> {
        let affected = sessions.filter { session in
            session.isOpen && threads.contains { thread in
                session.placement == .docked(thread)
                    || Self.filed(session).map { Self.sameConversation($0, thread) } == true
            }
        }
        // Why: a scheduled draft that is due goes out as soon as no composer has it; it stays claimed while it waits
        let holds = affected.compactMap { holdDraft($0.draftKey) }
        for session in affected {
            hide(session)
            session.stopObserving()
        }
        let restore = applyLocally()
        let id = UUID()
        pendingThreadDiscards[id] = PendingThreadDiscard(threads: threads, sessions: affected, restore: restore,
                                                         holds: holds)
        let title: LocalizedStringResource = threads.count == 1 ? "Deleted draft" : "Deleted \(threads.count) drafts"
        push(title, .deleteDrafts(batch: id), expiresAt: undoDeadline(after: NoticeCenter.seconds(timing.discardWindow)),
             threads: threads)
        let timing = self.timing
        let task = Task { [weak self] in
            try? await timing.sleep(timing.discardWindow)
            await self?.finishDeletingDrafts(id)
        }
        track(task)
        let finding = holdScheduledDrafts(in: threads, pending: id)
        let composed = affected.filter { $0.canPersist && $0.sendAt != nil }.compactMap(\.draftKey)
        let parking = Task { [weak self] () -> [ParkedSchedule] in
            let found = await finding.value
            guard let self, let unscheduling = self.parkSchedules(of: composed + found) else { return [] }
            return await unscheduling.value
        }
        parkedSchedules[id] = parking
        track(Task { _ = await parking.value })
        return task
    }

    // The conversation a composer's stored draft is filed under: the stored row's, or a reply's own conversation. A
    // forward's draft is not filed under the conversation it forwards
    static func filed(_ session: ComposeSession) -> ThreadKey? {
        if let draftThread = session.draftThread { return draftThread }
        return session.mode == .reply || session.mode == .replyAll ? session.thread : nil
    }

    // Why: a scheduled draft of these conversations that no composer has open would still be sent if it came due
    // inside the window, after the person deleted it. Each is claimed until the delete is stored or undone
    private func holdScheduledDrafts(in threads: [ThreadKey], pending id: UUID) -> Task<[DraftKey], Never> {
        let data = environment.data
        let accounts = Set(threads.map(\.account))
        return Task { [weak self] () -> [DraftKey] in
            var found: [DraftKey] = []
            for account in accounts {
                let rows = await Self.first(data.drafts(account, review: false)) ?? []
                found += rows.filter { row in
                    row.status == .scheduled
                        && row.thread.map { filed in threads.contains { Self.sameConversation(filed, $0) } } == true
                }.map(\.id)
            }
            // Undone or stored already: nothing is held, and no schedule is taken off
            guard let self, self.pendingThreadDiscards[id] != nil else { return [] }
            self.pendingThreadDiscards[id]?.scheduledDrafts = found
            let held = Set(self.pendingThreadDiscards[id]?.holds ?? [])
            for key in found where !held.contains(key) {
                if let hold = self.holdDraft(key) { self.pendingThreadDiscards[id]?.holds.append(hold) }
            }
            return found
        }
    }

    func finishDeletingDrafts(_ id: UUID) async {
        guard let pending = pendingThreadDiscards.removeValue(forKey: id) else { return }
        defer { for key in pending.holds { releaseDraft(key) } }
        let parked = await parkedSchedules.removeValue(forKey: id)?.value ?? []
        for session in pending.sessions {
            await session.settle()
            session.expectsDraftGone = true
        }
        guard let commands = environment.commands else { return }
        let deleting = Set(pending.scheduledDrafts + pending.holds + pending.sessions.compactMap(\.draftKey))
            .subtracting(discardedHere)
        discardedHere.formUnion(deleting)
        do {
            try await commands.discardDrafts(in: pending.threads)
        } catch MailPortError.notFound(_) {
            // Deleted elsewhere already: nothing to bring back
        } catch {
            discardedHere.subtract(deleting)
            pending.restore()
            for session in pending.sessions { reopen(session) }
            let (passed, failed) = await restoreParked(parked)
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            environment.notices.post(Self.failureText(String(localized: "Couldn't delete the draft. \(detail)"),
                                                      passed: passed, failed: failed), style: .error)
            return
        }
        for key in pending.sessions.compactMap(\.draftKey) { recovery.remove(key) }
        // Text kept as a new draft that was never stored goes with the delete
        for session in pending.sessions { session.dropKeptText() }
        await reportDraftsAlreadyGoing(Set(pending.scheduledDrafts + pending.holds))
    }

    // Why: the store leaves a draft that is already going out alone, so "Deleted draft" was not true for it. The
    // others were deleted, so a reminder waiting for their send goes with them
    private func reportDraftsAlreadyGoing(_ keys: Set<DraftKey>) async {
        var going = 0
        for key in keys {
            if await isOnItsWay(key) { going += 1 } else { await forgetSendReminderIfDiscarded(key) }
        }
        guard going > 0 else { return }
        let text = going == 1
            ? String(localized: "One draft wasn't deleted: it was already on its way.")
            : String(localized: "\(going) drafts weren't deleted: they were already on their way.")
        environment.notices.post(text, style: .info, duration: NoticeCenter.infoDuration)
    }

    func undoDeletingDrafts(_ id: UUID) {
        guard let pending = pendingThreadDiscards.removeValue(forKey: id) else { return }
        pending.restore()
        for session in pending.sessions { reopen(session) }
        for key in pending.holds { releaseDraft(key) }
        unpark(parkedSchedules.removeValue(forKey: id), deleted: true)
    }
}
