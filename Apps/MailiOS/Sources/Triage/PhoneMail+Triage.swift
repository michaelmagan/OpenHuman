import Foundation
import MailActions
import MailFeatures
import MailModel
import OpenHumanCore

extension PhoneMail {
    func threadRow(_ key: ThreadKey) -> ThreadRow? {
        list?.row(for: key) ?? router.unifiedInbox?.threadRows(for: [key]).first
    }

    /// The context an action on `keys` runs in: those conversations as the selection, the first as the focus.
    func triageContext(for keys: [ThreadKey]) -> ActionContext {
        var context = router.contentContext()
        guard let first = keys.first else { return context }
        let rows = keys.compactMap(threadRow)
        let mutedLabel = router.accounts.first { $0.id == first.account }?.mutedLabel?.id
        context.scope = .list
        context.account = first.account
        context.location = isUnified ? .system(.inbox) : context.location
        context.focusedThread = first
        context.focusedMessage = nil
        context.selection = keys
        context.checkedCount = keys.count > 1 ? keys.count : 0
        context.hasRows = !shownRows.isEmpty
        context.sender = rows.first?.participants.first(where: { !$0.isMe })?.email.lowercased()
        let complete = rows.count == keys.count && !rows.isEmpty
        var allMuted = false
        if complete, let mutedLabel { allMuted = rows.allSatisfy { $0.userLabelIDs.contains(mutedLabel) } }
        context.targets = TargetState(
            anyUnread: rows.contains { $0.isUnread },
            allStarred: complete && rows.allSatisfy(\.isStarred),
            anySnoozed: rows.contains { $0.snoozedUntil != nil },
            anyReminder: rows.contains { $0.reminderAt != nil },
            allMuted: allMuted,
            anyDraft: rows.contains { $0.draftCount > 0 },
            anyScheduled: rows.contains { $0.scheduledSendAt != nil })
        return context
    }

    func availability(of id: ActionID, for keys: [ThreadKey]) -> ActionAvailability {
        // Why: the registry's presenter is the overlay center, which exists only once something asks for it
        _ = environment.overlays
        return environment.actions.availability(id, host: router, context: triageContext(for: keys))
    }

    @discardableResult
    func performTriage(_ id: ActionID, on keys: [ThreadKey], source: ActionSource = .menu) -> Bool {
        guard !keys.isEmpty else { return false }
        return environment.actions.perform(id, source: source, host: router, context: triageContext(for: keys))
    }

    /// Runs a row or bulk action. Actions that ask for a label, folder, time or split show their sheet; the rest run.
    func runTriage(_ id: ActionID, on keys: [ThreadKey], source: ActionSource = .menu) {
        guard let first = keys.first else { return }
        triage.lastThread = first
        switch id {
        case .label, .createLabel:
            present(.labelPicker(keys))
        case .move:
            present(.movePicker(keys))
        case .snooze:
            if keys.count == 1 {
                askReminder(first, source: source)
            } else {
                present(.timePicker(PhoneTimePickRequest(purpose: .snooze, threads: keys)))
            }
        case .remind:
            present(.timePicker(PhoneTimePickRequest(purpose: .remind, threads: [first])))
        case .explainPlacement:
            present(.importanceExplain(first))
        case .addToSplit:
            present(.splitPicker(keys))
        case .rescheduleSend:
            triage.reschedulingThreads = keys
            performTriage(id, on: [first], source: source)
        case .unsubscribe, .unsubscribeAndDone, .unsubscribeAndTrash:
            unsubscribe(id, from: first, source: source)
        default:
            performTriage(id, on: keys, source: source)
        }
    }

    private func unsubscribe(_ id: ActionID, from key: ThreadKey, source: ActionSource) {
        let data = environment.data
        Task { @MainActor [weak self] in
            var message: MessageKey?
            do {
                for try await detail in data.threadDetail(key) {
                    message = detail?.messages.last { !$0.isMine(in: self) }?.id ?? detail?.messages.last?.id
                    break
                }
            } catch {}
            guard let self else { return }
            guard let message else {
                self.notices.post("Couldn't read this conversation", style: .error)
                return
            }
            var context = self.triageContext(for: [key])
            context.focusedMessage = message
            self.environment.actions.perform(id, source: source, host: self.router, context: context)
        }
    }

    /// Opens a row: a conversation, a draft in Drafts and Scheduled, or a row of All Inboxes in its own account.
    func openRow(_ key: ThreadKey) {
        if let unified = router.unifiedInbox {
            unified.setCursor(key)
            unified.openCursor()
        } else {
            router.openRow(key)
        }
    }

    /// Marks the sender of `key` as a VIP.
    func markVIP(_ key: ThreadKey) {
        guard let row = threadRow(key), let sender = row.participants.first(where: { !$0.isMe }) else { return }
        triage.lastThread = key
        let suggestion = VIPSuggestion(account: key.account, email: sender.email.lowercased(), name: sender.name,
                                       recentReplies: 0, score: 0)
        let center = environment.vips
        let notices = self.notices
        Task { @MainActor in
            do { try await center.accept(suggestion) } catch {
                notices.post("Couldn't mark \(suggestion.displayName) as VIP", style: .error)
            }
        }
    }

    func isVIPSender(of key: ThreadKey) -> Bool {
        guard let row = threadRow(key) else { return false }
        return environment.vips.hasVIPSender(row)
    }

    var canUndo: Bool { environment.undo?.canUndo ?? false }
    var canRedo: Bool { environment.undo?.canRedo ?? false }

    var undoTitle: String? { environment.undo?.nextUndo.map { String(localized: $0.title) } }
    var redoTitle: String? { environment.undo?.redoStack.last.map { String(localized: $0.title) } }

    func undo() { environment.actions.perform(.undo, source: .menu, host: router) }
    func redo() { environment.actions.perform(.redo, source: .menu, host: router) }
}

private extension MessageSummary {
    @MainActor
    func isMine(in phone: PhoneMail?) -> Bool {
        guard let address = from?.email, let account = phone?.router.accounts.first(where: { $0.id == id.account })
        else { return false }
        return account.account.isMe(address)
    }
}
