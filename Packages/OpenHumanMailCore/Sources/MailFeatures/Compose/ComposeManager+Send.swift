import Foundation
import MailActions
import MailModel
import OpenHumanCore

extension ComposeManager {
    @discardableResult
    public func perform(_ id: ActionID, in session: ComposeSession, source: ActionSource = .toolbar) -> Bool {
        let registry = environment.actions
        if case .disabled(let reason) = registry.availability(id, host: session), reason.announces,
           id == .send || id == .sendLater {
            session.notice = refusal(for: session)
        }
        return registry.perform(id, source: source, host: session)
    }

    func refusal(for session: ComposeSession) -> ComposeSession.Notice {
        ComposeSession.Notice(.error, String(localized: "Not sent: sending isn't available here."))
    }

    var canSend: Bool { environment.commands != nil }

    public var canSendInThisProcess: Bool { canSend }

    public var offersSendLater: Bool { environment.actions.contains(.sendLater) }

    func send(_ session: ComposeSession) -> ActionPerformance {
        guard session.isOpen else { return .notHandled }
        guard canSend else {
            session.notice = refusal(for: session)
            refuseRowAction(.send)
            return .done
        }
        guard sendsStarting.insert(session.id).inserted else { return .done }
        let keepsAtPress = session.keepCount
        return .started(Task {
            await self.performSend(session, keepsAtPress: keepsAtPress)
            self.sendsStarting.remove(session.id)
        })
    }

    /// True when the send must stop because this window kept its text as a new draft after Send was pressed, or a
    /// kept draft lost attachments no send has stopped for yet. Either way the notice says why, and the composer stays
    /// open so the user sees what would go out.
    func stopsForKeptDraft(_ session: ComposeSession, keepsAtPress: Int, key: DraftKey, scheduling: Bool) -> Bool {
        if let dropped = session.takeDroppedAttachmentsNotice(scheduling: scheduling) {
            session.notice = dropped
            return true
        }
        // The keep's own notice is already showing
        return session.keepCount != keepsAtPress || session.draftKey != key
    }

    private func performSend(_ session: ComposeSession, keepsAtPress: Int) async {
        await session.preparation?.value
        await session.fromResolution?.value
        guard session.isOpen, held[session.id] == nil, canSend, let commands = environment.commands else { return }
        if let blocked = blockingNotice(session) {
            session.notice = blocked
            return
        }
        if session.linkRecipients != nil, !session.linkConfirmed {
            session.isLinkConfirmationShown = true
            return
        }
        let unfilled = session.unfilledPlaceholders
        if !unfilled.isEmpty, !session.placeholdersAcknowledged {
            session.placeholdersAcknowledged = true
            let names = unfilled.map { "“\($0)”" }.joined(separator: ", ")
            session.notice = ComposeSession.Notice(.warning, String(localized: "\(names) may still need filling in. Press ⌘↵ again to send anyway."))
            return
        }
        if warnsBeforeSending(session, .send) { return }
        if await asksSendConfirmation(session, .send) { return }
        // Why: an Undo of this send leaves a plain draft without the schedule, and says so
        let wasScheduled = session.sendAt != nil
        // Why: the forced save comes first, before any other wait, so a pending autosave is cancelled rather than run
        guard await session.save(force: true), let key = session.draftKey else {
            guard stillSending(session) else { return }
            session.notice = ComposeSession.Notice(.error, String(localized: "Couldn't save the draft, so it wasn't sent."),
                                                   offersSendAgain: true)
            return
        }
        let seconds = AppSettings.undoSendHold(await Self.read(environment.settings, AppSettings.undoSendSeconds) ?? 10)
        undoSendSeconds = seconds
        let marksDone = await marksDoneWhenSent(session)
        await adoptScheduledReminder(of: session, draft: key)
        // Why: Discard or Delete pressed while the save or these reads ran wins; it owns the draft from here
        guard stillSending(session) else { return }
        // Why: the stored draft may have been sent or deleted elsewhere during this save; what the save kept as a new
        // draft can lack attachments, and sending it would also send a second copy of a message that went out
        if stopsForKeptDraft(session, keepsAtPress: keepsAtPress, key: key, scheduling: false) { return }
        session.expectsDraftGone = true
        let token: SendToken
        let intentWrite: Task<Void, Never>?
        do {
            token = try await commands.send(key, undoWindow: .seconds(seconds))
        } catch {
            session.expectsDraftGone = false
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            session.notice = ComposeSession.Notice(.error, String(localized: "Couldn't send. \(detail)"), offersSendAgain: true)
            return
        }
        // Why: the composer stays open until `hide` below, so Discard or Delete can still be pressed during each wait
        // from here on. Each check lets the discard win while the send can still be cancelled
        if await yieldsToDiscard(session, token: token, commands: commands) { return }
        intentWrite = await rememberSendReminder(of: session, draft: key)
        if await yieldsToDiscard(session, token: token, commands: commands, intentWrite: intentWrite) { return }
        var earlier: Set<MessageKey> = []
        if let thread = session.thread { earlier = await knownMessages(in: thread) }
        if await yieldsToDiscard(session, token: token, commands: commands, intentWrite: intentWrite) { return }
        addOutgoing(session, earlier: earlier)
        hide(session)
        returnToList(after: session)
        let heldSend = HeldSend(session: session, token: token, wasScheduled: wasScheduled)
        held[session.id] = heldSend
        if marksDone, let thread = session.thread { await archiveAfterSend(PendingSendDone(draft: key, thread: thread)) }
        let title: LocalizedStringResource = session.mode == .reply || session.mode == .replyAll
            ? "Reply sent."
            : "Sending to \(Self.recipientSummary(session.allRecipients))…"
        let window = token.sendAfter.timeIntervalSince(timing.now())
        addSending(session, draft: key, state: .queued(until: Date().addingTimeInterval(window)))
        push(title, .send(session: session.id, token: token), expiresAt: undoDeadline(after: window), view: session.id)
        track(watchHeldSend(heldSend, draft: key))
        // Why: the send counts as started only once its reminder intent is stored, so a crash can't lose it
        await intentWrite?.value
    }

    // A plain close while the save runs still sends, as it did before; only a discard or delete of the draft stops it
    private func stillSending(_ session: ComposeSession) -> Bool {
        pendingDiscards[session.id] == nil && held[session.id] == nil
            && !pendingThreadDiscards.values.contains { $0.sessions.contains { $0 === session } }
    }

    // A discard or delete pressed after the send was stored owns the draft. The send is still inside its undo window,
    // so it is cancelled and the discard then finishes on a plain draft. Returns true when the send was given up.
    // With no undo window the cancel can come too late: the message is going out, so the discard gives way instead
    // and never reports "Couldn't discard" for a message already sent
    private func yieldsToDiscard(_ session: ComposeSession, token: SendToken, commands: any MailCommanding,
                                 intentWrite: Task<Void, Never>? = nil) async -> Bool {
        guard !stillSending(session) else { return false }
        if (try? await commands.cancelSend(token)) == true {
            await intentWrite?.value
            if intentWrite != nil { forgetSendReminder(token.draft) }
            session.expectsDraftGone = false
            return true
        }
        giveUpDiscards(of: session)
        return false
    }

    private func giveUpDiscards(of session: ComposeSession) {
        if let pending = pendingDiscards.removeValue(forKey: session.id) {
            releaseDraft(pending.hold)
            // Why: its "Discarded draft" and Undo would be wrong; the message is going out
            if let entry = pending.undoEntry { environment.undo?.discard(entry) }
            environment.notices.post(Self.tooLateToDiscardText, style: .info)
        }
        for (id, pending) in pendingThreadDiscards where pending.sessions.contains(where: { $0 === session }) {
            pendingThreadDiscards[id]?.sessions.removeAll { $0 === session }
        }
    }

    static let tooLateToDiscardText = String(localized: "Too late to discard: the message is already on its way.")

    // Why: a due scheduled draft waits while its composer is open, which a person away from that window can't see. The
    // notice says so and offers both ways out; it goes when the composer no longer has the draft. The scheduler reports
    // the hold on every pass, so a notice dismissed or not yet shown (a composer reopened by Undo) comes back
    func scheduledSendHeldOpen(_ key: DraftKey, dueAt: Date? = nil) {
        guard let session = sessions.first(where: { $0.isOpen && $0.draftKey == key }) else { return }
        if let shown = heldOpenNotices[key], environment.notices.toasts.contains(where: { $0.id == shown }) { return }
        let who = Self.recipientSummary(session.allRecipients)
        let text: String
        if let dueAt {
            let when = formatSendAt(dueAt)
            text = String(localized: "Scheduled message to \(who) was due \(when). It's waiting because its draft is open.")
        } else {
            text = String(localized: "Scheduled message to \(who) is due. It's waiting because its draft is open.")
        }
        postHeldOpenNotice(text, for: key, style: .info)
    }

    // Why: the scheduler gave up on a send held open too long; the waiting notice would now promise a send that won't
    // happen. Returns false when no composer has the draft, so the caller tells the person another way
    @discardableResult
    func scheduledSendHeldOpenExpired(_ key: DraftKey) -> Bool {
        guard let session = sessions.first(where: { $0.isOpen && $0.draftKey == key }) else { return false }
        if let shown = heldOpenNotices.removeValue(forKey: key) { environment.notices.dismiss(shown) }
        let who = Self.recipientSummary(session.allRecipients)
        let text = String(localized: "Scheduled message to \(who) wasn't sent: its time passed while the draft was open.")
        postHeldOpenNotice(text, for: key, style: .error)
        return true
    }

    private func postHeldOpenNotice(_ text: String, for key: DraftKey, style: Toast.Style) {
        heldOpenNotices[key] = environment.notices.post(
            text, style: style, actionTitle: String(localized: "Send now"), duration: nil, pinned: true,
            secondary: NoticeCenter.Choice(String(localized: "Show draft")) { [weak self] in self?.showHeldOpenDraft(key) },
            action: { [weak self] in self?.sendHeldOpenDraft(key) })
    }

    private func showHeldOpenDraft(_ key: DraftKey) {
        heldOpenNotices[key] = nil
        guard let session = sessions.first(where: { $0.isOpen && $0.draftKey == key }) else { return }
        showPlace(of: session)
        bringForward(session)
    }

    // The composer's own send: its save, its checks and the normal undo window all apply
    private func sendHeldOpenDraft(_ key: DraftKey) {
        heldOpenNotices[key] = nil
        guard let session = sessions.first(where: { $0.isOpen && $0.draftKey == key }) else { return }
        showPlace(of: session)
        bringForward(session)
        perform(.send, in: session)
    }

    // A held-open notice goes once no open composer has its draft
    func dropHeldOpenNotices() {
        guard !heldOpenNotices.isEmpty else { return }
        let open = Set(sessions.filter(\.isOpen).compactMap(\.draftKey))
        for (key, toast) in heldOpenNotices where !open.contains(key) {
            heldOpenNotices[key] = nil
            environment.notices.dismiss(toast)
        }
    }

    static func recipientSummary(_ recipients: [EmailAddress]) -> String {
        let names = recipients.map(RecipientParser.displayName)
        switch names.count {
        case 0: return String(localized: "no one")
        case 1: return names[0]
        case 2: return String(localized: "\(names[0]) and \(names[1])")
        default: return String(localized: "\(names[0]) and \(names.count - 1) others")
        }
    }

    func blockingNotice(_ session: ComposeSession) -> ComposeSession.Notice? {
        if session.instantReply?.isPreviewingUnaccepted == true {
            session.instantReply?.sendRefused()
            return ComposeSession.Notice(.warning, String(localized: "The quick reply isn't in your message yet. Press ↵ to put it in, or type your own."))
        }
        for field in [session.to, session.cc, session.bcc] { field.commitText() }
        if session.allRecipients.isEmpty {
            return ComposeSession.Notice(.error, String(localized: "Add at least one recipient."))
        }
        if let invalid = (session.to.invalidTokens + session.cc.invalidTokens + session.bcc.invalidTokens).first {
            return ComposeSession.Notice(.error, String(localized: "“\(invalid.email)” is not a valid address. Fix it before sending."))
        }
        if session.attachmentBytes > AttachmentLimits.maxTotalBytes { return ComposeSession.tooLargeNotice }
        return nil
    }

    private func watchHeldSend(_ heldSend: HeldSend, draft key: DraftKey) -> Task<Void, Never> {
        let timing = self.timing
        let (session, token) = (heldSend.session, heldSend.token)
        return Task { [weak self] in
            let wait = token.sendAfter.timeIntervalSince(timing.now())
            if wait > 0 { try? await timing.sleepUntilSend(.milliseconds(Int(wait * 1000))) }
            guard let self, self.held[session.id]?.watcher == heldSend.watcher else { return }
            self.held[session.id] = nil
            self.goingOut[session.id] = heldSend
            self.setOutgoing(session.id, .sending)
            self.setSending(session.id, .sending)
            await self.reportOutcome(session, token: token, draft: key, watcher: heldSend.watcher)
            if self.goingOut[session.id]?.watcher == heldSend.watcher { self.goingOut[session.id] = nil }
        }
    }

    // `watcher` is set while the send is in `goingOut`; an Undo that cancels it ends the report without a word
    private func reportOutcome(_ session: ComposeSession, token: SendToken, draft key: DraftKey,
                               watcher: UUID? = nil) async {
        let queued = QueuedSendNotice(manager: self, session: session.id, account: session.account.id)
        defer { queued.stop() }
        do {
            for try await row in environment.data.draft(key) {
                if let watcher, goingOut[session.id]?.watcher != watcher { return }
                guard let row else {
                    sent(session, draft: key)
                    return
                }
                switch row.status {
                case .sending:
                    queued.stillSending()
                case .sent:
                    sent(session, draft: key)
                    return
                case .failed, .editing:
                    // An Undo under way cancelled it, or is about to learn it could not
                    if watcher != nil, undoingSends.contains(session.id) {
                        reportsStoppedForUndo.insert(session.id)
                        return
                    }
                    sendFailed(session, draft: key)
                    return
                case .scheduled, .discarded:
                    setOutgoing(session.id, nil)
                    removeSending(session.id)
                    if row.status == .scheduled { releaseSendDone(key) } else { forgetSendDone(key) }
                    return
                }
            }
        } catch {}
    }

    private func sent(_ session: ComposeSession, draft key: DraftKey) {
        session.stopObserving()
        recovery.remove(key)
        setOutgoing(session.id, .sent)
        setSending(session.id, .sent)
        let id = session.id
        environment.notices.post(String(localized: "Sent."), style: .info, actionTitle: String(localized: "View"),
                                 duration: environment.notices.timing.brief) { [weak self] in _ = self?.showSending(id) }
        sendWentOut(key, thread: session.thread)
        if session.scheduling != nil { environment.schedulingIfStarted?.replySent(session) }
        if session.pendingReminder != nil {
            track(Task { await self.setPendingReminder(of: session, draft: key) })
        } else {
            track(Task { await self.setAutoReminder(of: session, draft: key) })
        }
    }

    private func sendFailed(_ session: ComposeSession, draft key: DraftKey) {
        forgetSendDone(key)
        session.expectsDraftGone = false
        setOutgoing(session.id, nil)
        setSending(session.id, .failed)
        let id = session.id
        environment.notices.post(String(localized: "Couldn't send. Saved as draft."), style: .error,
                                 actionTitle: String(localized: "Open draft"), duration: nil,
                                 secondary: viewChoice(id)) { [weak self] in
            self?.removeSending(id)
            self?.openDraft(key)
        }
    }

    func undoSend(session id: UUID, token: SendToken) async throws {
        guard let commands = environment.commands else { return }
        guard let heldSend = held.removeValue(forKey: id) else {
            try await undoGoingOut(session: id, token: token, commands: commands)
            return
        }
        let cancelled: Bool
        do {
            cancelled = try await commands.cancelSend(token)
        } catch {
            let again = HeldSend(session: heldSend.session, token: token, wasScheduled: heldSend.wasScheduled)
            held[id] = again
            track(watchHeldSend(again, draft: token.draft))
            throw error
        }
        if cancelled {
            forgetSendDone(token.draft)
            setOutgoing(id, nil)
            removeSending(id)
            showPlace(of: heldSend.session)
            reopen(heldSend.session)
            if heldSend.wasScheduled { heldSend.session.notice = Self.unscheduledByUndoNotice }
        } else {
            setOutgoing(id, .sending)
            setSending(id, .sending)
            environment.notices.post(String(localized: "Too late to undo: the message is already on its way."),
                                     style: .info, duration: NoticeCenter.infoDuration)
            track(Task { [weak self] in await self?.reportOutcome(heldSend.session, token: token, draft: token.draft) })
        }
    }

    // Why: the undo window ended a moment ago, but the store can still cancel the send until the drainer takes it. An
    // Undo pressed now either cancels it or says it is too late; it never reports success while the message goes out
    private func undoGoingOut(session id: UUID, token: SendToken, commands: any MailCommanding) async throws {
        // A second Undo of the same send while the first is still asking the store leaves it to the first
        guard !undoingSends.contains(id) else { return }
        guard let going = goingOut[id] else {
            await tooLateToUndo(token.draft)
            return
        }
        undoingSends.insert(id)
        defer { undoingSends.remove(id) }
        let cancelled: Bool
        do {
            cancelled = try await commands.cancelSend(token)
        } catch {
            resumeReporting(going, token: token)
            throw error
        }
        guard cancelled else {
            await tooLateToUndo(token.draft)
            resumeReporting(going, token: token)
            return
        }
        if goingOut[id]?.watcher == going.watcher { goingOut[id] = nil }
        reportsStoppedForUndo.remove(id)
        forgetSendDone(token.draft)
        setOutgoing(id, nil)
        removeSending(id)
        showPlace(of: going.session)
        reopen(going.session)
        if going.wasScheduled { going.session.notice = Self.unscheduledByUndoNotice }
    }

    static let unscheduledByUndoNotice = ComposeSession.Notice(
        .info, String(localized: "Not sent. It's a draft now and no longer scheduled."))

    // A report that stopped when the row left `sending` during the undo starts again for what happens next. One that
    // is still running, or already told the outcome, is left alone
    private func resumeReporting(_ going: HeldSend, token: SendToken) {
        let id = going.session.id
        guard reportsStoppedForUndo.remove(id) != nil else { return }
        setOutgoing(id, .sending)
        setSending(id, .sending)
        track(Task { [weak self] in await self?.reportOutcome(going.session, token: token, draft: token.draft) })
    }

    // Said only while the message is on its way or gone; a send that failed is reported as that instead
    private func tooLateToUndo(_ draft: DraftKey) async {
        let row = await Self.first(environment.data.draft(draft)) ?? nil
        guard row == nil || row?.status == .sending || row?.status == .sent else { return }
        environment.notices.post(String(localized: "Too late to undo: the message is already on its way."),
                                 style: .info, duration: NoticeCenter.infoDuration)
    }

    func asksSendConfirmation(_ session: ComposeSession, _ kind: ComposeSession.SendConfirmation.Kind) async -> Bool {
        guard environment.isLiveAccount else { return false }
        if session.sendConfirmed {
            session.sendConfirmed = false
            return false
        }
        guard await Self.read(environment.settings, SendSettings.confirmEverySend) ?? false else { return false }
        let who = Self.recipientSummary(session.allRecipients)
        let when: String? = if case .schedule(let date) = kind { formatSendAt(date) } else { nil }
        let title = when == nil ? String(localized: "Send this message?") : String(localized: "Schedule this message?")
        let message = when.map { String(localized: "It goes out at \($0), to \(who).") }
            ?? String(localized: "It goes to \(who).")
        let confirm = when == nil ? String(localized: "Send") : String(localized: "Schedule")
        session.sendConfirmation = ComposeSession.SendConfirmation(kind: kind, title: title, message: message,
                                                                   confirmTitle: confirm)
        return true
    }

    public func confirmSend(in session: ComposeSession, stopAsking: Bool = false) {
        guard let card = session.sendConfirmation else { return }
        session.sendConfirmation = nil
        session.sendConfirmed = true
        if stopAsking, let settings = environment.settings {
            track(Task { try? await settings.set(SendSettings.confirmEverySend, false) })
        }
        switch card.kind {
        case .send:
            perform(.send, in: session, source: .keyboard)
        case .schedule(let date):
            track(Task { [weak self] in await self?.schedule(session, at: date) })
        }
    }

    func warnsBeforeSending(_ session: ComposeSession, _ kind: ComposeSession.SendConfirmation.Kind) -> Bool {
        guard environment.isLiveAccount else { return false }
        if session.preSendChecked {
            session.preSendChecked = false
            return false
        }
        guard let warning = PreSendWarning(issues: session.preSendIssues, kind: kind) else { return false }
        session.preSendWarning = warning
        return true
    }

    public func confirmPreSendWarning(_ warning: PreSendWarning, in session: ComposeSession) {
        session.preSendWarning = nil
        session.preSendChecked = true
        switch warning.kind {
        case .send:
            perform(.send, in: session, source: .keyboard)
        case .schedule(let date):
            track(Task { [weak self] in await self?.schedule(session, at: date) })
        }
    }

    func sendLater(_ session: ComposeSession) -> ActionPerformance {
        guard session.isOpen else { return .notHandled }
        guard canSend else {
            session.notice = refusal(for: session)
            refuseRowAction(.sendLater)
            return .done
        }
        guard session.source == .user || session.review == .approved else {
            session.notice = ComposeSession.Notice(.error, String(localized: "An agent wrote this draft. Review it before scheduling it."))
            return .done
        }
        environment.overlays.presentSendLater(draftTargets: session.thread.map { [$0] } ?? [],
                                              condition: session.sendAt == nil ? .always : session.sendCondition,
                                              scheduleWithCondition: { [weak self] date, condition in
            guard let self else { return }
            self.track(Task { await self.schedule(session, at: date, condition: condition) })
        })
        return .done
    }

    func schedule(_ session: ComposeSession, at date: Date, condition: SendLaterCondition? = nil) async {
        let keepsAtPress = session.keepCount
        let condition = condition ?? pendingSendConditions.removeValue(forKey: session.id) ?? .always
        await session.preparation?.value
        await session.fromResolution?.value
        guard canSend, let commands = environment.commands else {
            session.notice = refusal(for: session)
            return
        }
        if let blocked = blockingNotice(session) {
            session.notice = blocked
            return
        }
        guard date.timeIntervalSince(timing.now()) >= Self.restoreLead else {
            session.notice = ComposeSession.Notice(.error, Self.tooSoonText)
            return
        }
        if session.linkRecipients != nil, !session.linkConfirmed {
            session.linkScheduleDate = date
            session.linkScheduleCondition = condition
            session.isLinkConfirmationShown = true
            return
        }
        if warnsBeforeSending(session, .schedule(date)) {
            pendingSendConditions[session.id] = condition
            return
        }
        if await asksSendConfirmation(session, .schedule(date)) {
            pendingSendConditions[session.id] = condition
            return
        }
        // Why: the old schedule may already be due; the scheduler must not send it while the new time is being stored
        let hold = holdDraft(session.draftKey)
        defer { releaseDraft(hold) }
        hide(session)
        returnToList(after: session)
        guard await session.save(force: true), let key = session.draftKey else {
            bringBack(session, String(localized: "Couldn't save the draft, so it wasn't scheduled."))
            return
        }
        if stopsForKeptDraft(session, keepsAtPress: keepsAtPress, key: key, scheduling: true) {
            let notice = session.notice
            showPlace(of: session)
            reopen(session)
            session.notice = notice
            return
        }
        let previous = session.sendAt
        let previousCondition = session.sendCondition
        do {
            if condition == .always {
                try await commands.scheduleSend(key, at: date)
            } else {
                try await commands.scheduleSend(key, at: date, condition: condition)
            }
        } catch {
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            bringBack(session, String(localized: "Couldn't schedule. \(detail)"))
            return
        }
        session.stopObserving()
        scheduled[session.id] = session
        addSending(session, draft: key, state: .scheduled(at: date))
        let when = formatSendAt(date) + (condition == .ifNoReply ? Self.ifNoReplySuffix : "")
        if let previous {
            push("Rescheduled for \(when)", .reschedule(draft: key.rawValue, to: previous, condition: previousCondition),
                 view: session.id)
        } else {
            push("Scheduled for \(when)", .schedule(session: session.id, draft: key.rawValue), view: session.id)
        }
        setPendingReminderOnSchedule(session)
    }

    public func confirmLinkRecipients(in session: ComposeSession) {
        session.confirmLinkRecipients()
        guard let date = session.linkScheduleDate else {
            perform(.send, in: session, source: .keyboard)
            return
        }
        let condition = session.linkScheduleCondition
        session.linkScheduleDate = nil
        track(Task { [weak self] in await self?.schedule(session, at: date, condition: condition) })
    }

    private func bringBack(_ session: ComposeSession, _ text: String) {
        showPlace(of: session)
        reopen(session)
        session.notice = ComposeSession.Notice(.error, text)
    }

    func cancelSendLater(_ session: ComposeSession) -> ActionPerformance {
        guard let key = session.draftKey, let at = session.sendAt, let commands = environment.commands else {
            return .notHandled
        }
        let condition = session.sendCondition
        return .started(Task { [weak self] in
            do {
                try await commands.cancelScheduledSend(key)
                guard let self else { return }
                // The scheduler, here or on another device, may have taken it first; the store then leaves it going out
                if await self.isOnItsWay(key) {
                    self.environment.notices.post(Self.tooLateToCancelText, style: .info,
                                                  duration: NoticeCenter.infoDuration)
                    return
                }
                self.forgetSending(draft: key)
                self.push("Send later canceled", .reschedule(draft: key.rawValue, to: at, condition: condition))
            } catch {
                let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
                session.notice = ComposeSession.Notice(.error, String(localized: "Couldn't cancel. \(detail)"))
            }
        })
    }

    func undoSchedule(session id: UUID, draft: DraftKey) async throws {
        try await environment.commands?.cancelScheduledSend(draft)
        let session = scheduled.removeValue(forKey: id)
        removeSending(id)
        if let session {
            showPlace(of: session)
            reopen(session)
        } else {
            // Its composer was let go when its line left the sending list
            openDraft(draft)
        }
    }

    func restoreSchedule(draft: DraftKey, at date: Date, condition: SendLaterCondition = .always) async throws {
        guard date.timeIntervalSince(timing.now()) >= Self.restoreLead else {
            environment.notices.post(String(localized: "That time has passed, so the earlier schedule wasn't restored."),
                                     style: .info)
            return
        }
        if condition == .always {
            try await environment.commands?.scheduleSend(draft, at: date)
        } else {
            try await environment.commands?.scheduleSend(draft, at: date, condition: condition)
        }
        if let index = sending.lastIndex(where: { $0.draft == draft }), case .scheduled = sending[index].state {
            sending[index].state = .scheduled(at: date)
        }
    }

    static let restoreLead: TimeInterval = 60

    static let tooLateToCancelText = String(localized: "Too late to cancel: the message is already on its way.")

    func isOnItsWay(_ key: DraftKey) async -> Bool {
        let row = await Self.first(environment.data.draft(key)) ?? nil
        return row?.status == .sending || row?.status == .sent
    }

    static let tooSoonText = String(localized: "Pick a time at least a minute from now.")

    static let ifNoReplySuffix = String(localized: " if no reply")

    func cancelScheduledSend(in thread: ThreadKey) -> ActionPerformance {
        guard let commands = environment.commands else {
            refuseRowAction(.cancelScheduledSend)
            return .done
        }
        return .started(Task { [weak self] in
            guard let self else { return }
            guard let row = await self.scheduledDraft(in: thread), let at = row.sendAt else {
                self.nothingScheduled()
                return
            }
            do {
                try await commands.cancelScheduledSend(row.id)
                // The scheduler may have taken it after the lookup; the store then leaves it going out
                if await self.isOnItsWay(row.id) {
                    self.environment.notices.post(Self.tooLateToCancelText, style: .info,
                                                  duration: NoticeCenter.infoDuration)
                    return
                }
                self.forgetSending(draft: row.id)
                self.push("Send later canceled", .reschedule(draft: row.id.rawValue, to: at, condition: row.sendCondition),
                          threads: [thread])
            } catch {
                let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
                self.environment.notices.post(String(localized: "Couldn't cancel the scheduled send. \(detail)"),
                                              style: .error)
            }
        })
    }

    func rescheduleSend(in thread: ThreadKey) -> ActionPerformance {
        guard canSend else {
            refuseRowAction(.rescheduleSend)
            return .done
        }
        return .started(Task { [weak self] in
            guard let self else { return }
            guard let row = await self.scheduledDraft(in: thread), let previous = row.sendAt else {
                self.nothingScheduled()
                return
            }
            guard row.canBeScheduled else {
                self.environment.notices.post(String(localized: "An agent wrote this draft. Review it before scheduling it."),
                                              style: .info, duration: NoticeCenter.infoDuration)
                return
            }
            if self.environment.isLiveAccount,
               await Self.read(self.environment.settings, SendSettings.confirmEverySend) ?? false {
                self.environment.notices.post(String(localized: "Confirm before sending is on: pick the new time in the draft (⇧⌘L)."),
                                              style: .info, duration: NoticeCenter.infoDuration)
                _ = await self.resumeDraft(in: thread, scheduledFirst: true).value
                return
            }
            let draft = row.id
            let current = row.sendCondition
            self.environment.overlays.presentSendLater(draftTargets: [thread], condition: current,
                                                       scheduleWithCondition: { [weak self] date, condition in
                guard let self else { return }
                self.track(Task {
                    await self.reschedule(draft, at: date, condition: condition, previous: previous,
                                          previousCondition: current, thread: thread)
                })
            })
        })
    }

    func reschedule(_ key: DraftKey, at date: Date, condition: SendLaterCondition = .always, previous: Date,
                    previousCondition: SendLaterCondition = .always, thread: ThreadKey?) async {
        guard canSend, let commands = environment.commands else {
            refuseRowAction(.rescheduleSend)
            return
        }
        guard date.timeIntervalSince(timing.now()) >= Self.restoreLead else {
            environment.notices.post(Self.tooSoonText, style: .info, duration: NoticeCenter.infoDuration)
            return
        }
        do {
            if condition == .always {
                try await commands.scheduleSend(key, at: date)
            } else {
                try await commands.scheduleSend(key, at: date, condition: condition)
            }
        } catch {
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            environment.notices.post(String(localized: "Couldn't reschedule. \(detail)"), style: .error)
            return
        }
        let when = formatSendAt(date) + (condition == .ifNoReply ? Self.ifNoReplySuffix : "")
        push("Rescheduled for \(when)", .reschedule(draft: key.rawValue, to: previous, condition: previousCondition),
             threads: thread.map { [$0] } ?? [])
    }

    private func refuseRowAction(_ id: ActionID) {
        let title = environment.actions.descriptor(id)?.title ?? String(localized: "This action")
        environment.actions.refuse(id, .unavailable(title))
    }

    func nothingScheduled() {
        environment.notices.post(String(localized: "Nothing is scheduled to send in this conversation any more"),
                                 style: .info, duration: NoticeCenter.infoDuration)
    }

    public func formatSendAt(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
        style.timeZone = calendar.timeZone
        let day = calendar.isDate(date, inSameDayAs: timing.now())
            ? String(localized: "today")
            : date.formatted(Date.FormatStyle(date: nil, time: nil, locale: locale, calendar: calendar,
                                              timeZone: calendar.timeZone).weekday(.abbreviated).month(.abbreviated).day())
        return "\(day) \(date.formatted(style))"
    }

    func discard(_ session: ComposeSession) -> ActionPerformance {
        guard session.isOpen else { return .notHandled }
        // Why: a past-due scheduled draft held for this composer would otherwise go out while the discard waits
        let hold = holdDraft(session.draftKey)
        hide(session)
        session.stopObserving()
        let wasPendingReview = session.review == .pending
        let parking = session.canPersist && session.sendAt != nil ? parkSchedules(of: session.draftKey.map { [$0] } ?? [])
                                                                  : nil
        pendingDiscards[session.id] = PendingDiscard(session: session, wasPendingReview: wasPendingReview, hold: hold,
                                                     parking: parking)
        if wasPendingReview, let key = session.draftKey, let commands = environment.commands, session.canPersist {
            track(Task { try? await commands.setReviewState(key, .rejected) })
        }
        let entry = push("Discarded draft", .discard(session: session.id),
                         expiresAt: undoDeadline(after: NoticeCenter.seconds(timing.discardWindow)))
        pendingDiscards[session.id]?.undoEntry = entry
        let timing = self.timing
        let id = session.id
        track(Task { [weak self] in
            try? await timing.sleep(timing.discardWindow)
            await self?.finishDiscard(id)
        })
        return .done
    }

    func finishDiscard(_ id: UUID) async {
        guard let pending = pendingDiscards.removeValue(forKey: id) else { return }
        defer { releaseDraft(pending.hold) }
        let session = pending.session
        let parked = await pending.parking?.value ?? []
        await session.settle()
        session.expectsDraftGone = true
        // Text kept as a new draft that was never stored goes with the discard
        session.dropKeptText()
        guard session.canPersist, let key = session.draftKey, let commands = environment.commands else { return }
        discardedHere.insert(key)
        do {
            try await commands.discardDraft(key)
        } catch MailPortError.notFound(_) {
            // Deleted elsewhere already: nothing to bring back
        } catch {
            discardedHere.remove(key)
            if pending.wasPendingReview { try? await commands.setReviewState(key, .pending) }
            let (passed, failed) = await restoreParked(parked)
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            bringBack(session, Self.failureText(String(localized: "Couldn't discard the draft. \(detail)"),
                                                passed: passed, failed: failed))
            return
        }
        recovery.remove(key)
        await forgetSendReminderIfDiscarded(key)
    }

    func undoDiscard(session id: UUID) async throws {
        guard let pending = pendingDiscards.removeValue(forKey: id) else { return }
        if pending.wasPendingReview, let key = pending.session.draftKey, let commands = environment.commands {
            do {
                try await commands.setReviewState(key, .pending)
            } catch {
                // Not undone: the discard stays pending, still holding the draft, and finishes after its window
                pendingDiscards[id] = pending
                throw error
            }
        }
        reopen(pending.session)
        // Released after the reopened composer has claimed the draft again
        releaseDraft(pending.hold)
        guard let parking = pending.parking else { return }
        let (passed, failed) = await restoreParked(await parking.value)
        if let notice = Self.unparkedNotice(passed: passed, failed: failed, deleted: false) {
            pending.session.notice = notice
        }
    }

    public func prepareForQuit() async {
        let commands = environment.commands
        for (id, heldSend) in held {
            held[id] = nil
            _ = try? await commands?.sendNow(heldSend.token)
        }
        await releaseHeldBatches()
        for id in Array(pendingDiscards.keys) { await finishDiscard(id) }
        for id in Array(pendingThreadDiscards.keys) { await finishDeletingDrafts(id) }
        for id in Array(pendingDraftDiscards.keys) { await finishDiscardingDraft(id) }
        for session in sessions where session.canPersist && (session.draftKey != nil || session.hasUserEdits) {
            if await session.save(), let key = session.draftKey { try? await commands?.flushDraft(key) }
        }
        await sendReminderUpdate?.value
        await sendDoneUpdate?.value
        // Why: a kept record removed above is otherwise still queued when the app exits, and the next launch would
        // store its text a second time and say it was unsent
        recovery.waitForPendingWrites()
    }

    public var heldSendCount: Int { held.count + heldBatchSendCount }

    public var hasQuitWork: Bool {
        !held.isEmpty || heldBatchSendCount > 0 || isQueuingBatch || !pendingDiscards.isEmpty || !pendingThreadDiscards.isEmpty
            || !pendingDraftDiscards.isEmpty
            || sessions.contains { $0.canPersist && $0.hasUserEdits }
    }

    // Where an undo window of `seconds` opened now ends, on the undo coordinator's clock, which decides expiry
    func undoDeadline(after seconds: TimeInterval) -> Date {
        environment.undo?.deadline(after: seconds) ?? Date().addingTimeInterval(seconds)
    }

    @discardableResult
    func push(_ title: LocalizedStringResource, _ action: ComposeUndoAction, expiresAt: Date? = nil,
              threads: [ThreadKey] = [], view: UUID? = nil, showsToast: Bool = true) -> UndoCoordinator.Entry.ID? {
        let secondary = view.map { viewChoice($0) }
        guard let undo = environment.undo, let payload = try? JSONEncoder().encode(action) else {
            environment.notices.post(String(localized: title), style: .info, secondary: secondary)
            return nil
        }
        let entry = UndoCoordinator.Entry(title: title, token: UndoToken(payload: payload), expiresAt: expiresAt,
                                          threads: threads, undoer: undoer, secondary: secondary)
        if let view { sendingUndoEntries[view] = entry.id }
        undo.push(entry, showsToast: showsToast)
        return entry.id
    }
}

enum ComposeUndoAction: Codable, Sendable {
    case send(session: UUID, token: SendToken)
    case schedule(session: UUID, draft: String)
    case reschedule(draft: String, to: Date, condition: SendLaterCondition)
    case discard(session: UUID)
    case sendBatch(batch: UUID)
    case deleteDrafts(batch: UUID)
    case discardStoredDraft(batch: UUID)
}

@MainActor
final class ComposeUndoer: MailUndoing {
    private weak var manager: ComposeManager?

    init(manager: ComposeManager) {
        self.manager = manager
    }

    nonisolated func undo(_ token: UndoToken) async throws -> UndoToken? {
        let action = try JSONDecoder().decode(ComposeUndoAction.self, from: token.payload)
        try await perform(action)
        return nil
    }

    private func perform(_ action: ComposeUndoAction) async throws {
        guard let manager else { return }
        switch action {
        case .send(let session, let token): try await manager.undoSend(session: session, token: token)
        case .schedule(let session, let draft): try await manager.undoSchedule(session: session, draft: DraftKey(draft))
        case .reschedule(let draft, let date, let condition):
            try await manager.restoreSchedule(draft: DraftKey(draft), at: date, condition: condition)
        case .discard(let session): try await manager.undoDiscard(session: session)
        case .sendBatch(let batch): try await manager.undoBatch(batch)
        case .deleteDrafts(let batch): manager.undoDeletingDrafts(batch)
        case .discardStoredDraft(let batch): manager.undoDiscardingDraft(batch)
        }
    }
}
