import Foundation
import MailModel

extension ComposeManager {
    /// The drafts a conversation shows after its messages: not one a composer has open, is sending or is discarding,
    /// so a draft is never shown twice. `shown` are the cards on screen now.
    public func draftCards(_ drafts: [DraftSummary], in thread: ThreadKey, shown: Set<DraftKey> = []) -> [DraftSummary] {
        guard !drafts.isEmpty else { return [] }
        let creating = sessions.contains { session in
            session.draftKey == nil && session.canPersist && session.thread.map { Self.sameConversation($0, thread) } == true
        }
        return Self.draftCards(drafts, inUse: draftKeysInUse(besides: drafts), discarding: discardingDrafts,
                               adding: !creating, shown: shown)
    }

    // Why: a reply composer stores its draft before it learns the draft's key; until then a new card could be its own
    static func draftCards(_ drafts: [DraftSummary], inUse: Set<DraftKey>, discarding: Set<DraftKey>,
                           adding: Bool = true, shown: Set<DraftKey> = []) -> [DraftSummary] {
        drafts.filter { !inUse.contains($0.id) && !discarding.contains($0.id) && (adding || shown.contains($0.id)) }
    }

    static func sameConversation(_ a: ThreadKey, _ b: ThreadKey) -> Bool {
        a == b || (a.account == b.account && a.gmailThreadID == b.gmailThreadID)
    }

    var draftKeysInUse: Set<DraftKey> { draftKeysInUse(besides: []) }

    // Why: a scheduled composer stands for its draft only while the draft is scheduled. One whose stored draft is back to
    // a plain draft (cancelled here, on another device or by a batch send) no longer hides that draft or blocks its Discard
    func draftKeysInUse(besides rows: [DraftSummary]) -> Set<DraftKey> {
        var keys = Set(sessions.compactMap(\.draftKey))
        for send in held.values { if let key = send.session.draftKey { keys.insert(key) } }
        for pending in pendingDiscards.values { if let key = pending.session.draftKey { keys.insert(key) } }
        let unscheduled = Set(rows.filter { $0.status != .scheduled }.map(\.id))
        for session in scheduled.values {
            if let key = session.draftKey, !unscheduled.contains(key) { keys.insert(key) }
        }
        return keys
    }

    func releaseScheduledComposers(of key: DraftKey) {
        for (id, session) in scheduled where session.draftKey == key { scheduled[id] = nil }
    }

    /// Continues a draft shown in its conversation: its composer opens under the conversation.
    @discardableResult
    public func continueDraft(_ draft: DraftSummary) -> Task<ComposeSession?, Never> {
        openDraft(draft.id)
    }

    // Discard on a draft shown in its conversation: the draft goes after the same window as a composer's Discard,
    // through the draft discard that leaves the conversation's messages alone. Nothing is sent.
    @discardableResult
    public func discardDraft(_ draft: DraftSummary) -> Task<Void, Never>? {
        guard environment.commands != nil else {
            environment.notices.post(String(localized: "Drafts can't be discarded here"), style: .info,
                                     duration: NoticeCenter.infoDuration)
            return nil
        }
        let key = draft.id
        if draft.status != .scheduled { releaseScheduledComposers(of: key) }
        guard !discardingDrafts.contains(key), !draftKeysInUse.contains(key) else { return nil }
        let id = UUID()
        discardingDrafts.insert(key)
        pendingDraftDiscards[id] = key
        if draft.status == .scheduled, let parking = parkSchedules(of: [key]) { parkedSchedules[id] = parking }
        push("Discarded draft", .discardStoredDraft(batch: id),
             expiresAt: undoDeadline(after: NoticeCenter.seconds(timing.discardWindow)),
             threads: draft.thread.map { [$0] } ?? [])
        let timing = self.timing
        let task = Task { [weak self] in
            try? await timing.sleep(timing.discardWindow)
            await self?.finishDiscardingDraft(id)
        }
        track(task)
        return task
    }

    func finishDiscardingDraft(_ id: UUID) async {
        guard let key = pendingDraftDiscards.removeValue(forKey: id) else { return }
        let parked = await parkedSchedules.removeValue(forKey: id)?.value ?? []
        // Why: opened in a composer meanwhile (from Drafts or a link); what is open there is not thrown away
        guard !draftKeysInUse.contains(key), let commands = environment.commands else {
            discardingDrafts.remove(key)
            let (passed, failed) = await restoreParked(parked)
            // A schedule that could not go back is said where the draft is open, or in the window
            if let notice = Self.unparkedNotice(passed: passed, failed: failed, deleted: false) {
                if let session = sessions.first(where: { $0.draftKey == key }) {
                    session.notice = notice
                } else {
                    postUnparkedNotice(passed: passed, failed: failed, deleted: false)
                }
            }
            return
        }
        discardedHere.insert(key)
        do {
            try await commands.discardDraft(key)
        } catch MailPortError.notFound(_) {
            // Deleted elsewhere already: nothing to bring back
        } catch {
            discardedHere.remove(key)
            discardingDrafts.remove(key)
            let (passed, failed) = await restoreParked(parked)
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            environment.notices.post(Self.failureText(String(localized: "Couldn't discard the draft. \(detail)"),
                                                      passed: passed, failed: failed), style: .error)
            return
        }
        // Why: kept hidden until the conversation's next update drops the draft, so it doesn't flash back
        recovery.remove(key)
        await forgetSendReminderIfDiscarded(key)
    }

    func undoDiscardingDraft(_ id: UUID) {
        guard let key = pendingDraftDiscards.removeValue(forKey: id) else { return }
        discardingDrafts.remove(key)
        unpark(parkedSchedules.removeValue(forKey: id), deleted: false)
    }

    // Undo of a Discard or Delete: the schedules it took off go back once taken off, and what could not is said
    func unpark(_ parking: Task<[ParkedSchedule], Never>?, deleted: Bool) {
        guard let parking else { return }
        track(Task { [weak self] in
            let parked = await parking.value
            guard let self else { return }
            let (passed, failed) = await self.restoreParked(parked)
            self.postUnparkedNotice(passed: passed, failed: failed, deleted: deleted)
        })
    }
}
