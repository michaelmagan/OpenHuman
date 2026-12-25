import Foundation
import MailActions
import MailModel
import OpenHumanCore

@MainActor
public final class ThreadActionHandler: ActionHandler {
    public static let coreIDs: [ActionID] = [.markDone, .moveToInbox, .trash, .spam, .notSpam, .toggleStar, .toggleRead,
                                             .label, .move, .removeLabel, .createLabel, .toggleCheck,
                                             .extendSelectionDown, .extendSelectionUp, .checkAll, .clearChecks,
                                             .removeLabelAndDone, .checkFromHere]
    public static let moduleIDs: [FeatureModuleID: [ActionID]] = [
        .reminders: [.remind, .unsnooze, .snooze, .clearReminder],
        .unsubscribe: [.unsubscribe, .unsubscribeAndDone, .unsubscribeAndTrash],
        .mute: [.toggleMute],
    ]

    private(set) weak var environment: AppEnvironment?
    let feedback: ActionFeedback
    public var timeZone: TimeZone = .current
    public var locale: Locale = .current
    // Why: one-click unsubscribe can't be undone once sent, so it waits out the undo toast; Undo drops it
    public var unsubscribeWindow: Duration = NoticeCenter.toastDuration
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    public private(set) var lastTask: Task<Void, Never>?
    private var heldUnsubscribes: [UUID: Task<Void, Never>] = [:]
    /// Set while an action runs on targets just matched with the place, so they are not matched again.
    private var matchingPlace = false
    private var canceledUnsubscribes: Set<UUID> = []

    init(environment: AppEnvironment, feedback: ActionFeedback) {
        self.environment = environment
        self.feedback = feedback
    }

    private var presenter: (any ActionPresenting)? { environment?.actions.presenter }

    private func canPresent(_ kind: ActionPresentation.Kind) -> ActionAvailability {
        presenter?.canPresent(kind) == true ? .enabled : .hidden
    }

    public func availability(of id: ActionID, in context: ActionContext, host: (any ActionHost)?) -> ActionAvailability {
        switch id {
        case .label, .move, .createLabel: canPresent(.labelPicker)
        case .snooze, .remind: canPresent(.remindPicker)
        case .unsubscribe, .unsubscribeAndDone, .unsubscribeAndTrash: canPresent(.openURL)
        case .toggleCheck, .extendSelectionDown, .extendSelectionUp, .checkAll, .clearChecks, .checkFromHere:
            (host as? AppRouter)?.active?.list == nil ? .hidden : .enabled
        default: .enabled
        }
    }

    public func perform(_ request: ActionRequest) -> ActionPerformance {
        if refusesUnseenTarget(request) { return .done }
        // Why: an intent names its conversations itself; only actions on the list's checks are matched with its place
        if request.source != .intent, !Self.picks.contains(request.id), ActionCatalog.descriptor(request.id)?.changesMail == true,
           let list = heldPlace(request.context.selection, host: request.host) {
            let started = inPlace(request.context.selection, list: list) { [weak self] kept in
                var context = request.context
                context.selection = kept
                let narrowed = ActionRequest(id: request.id, context: context, source: request.source, host: request.host)
                guard let self, case .started(let task) = self.perform(narrowed) else { return nil }
                return task
            }
            return .started(started)
        }
        let c = request.context
        let targets = c.selection
        let n = targets.count
        switch request.id {
        case .markDone:
            if c.location?.isRemindersList == true { return doneWithReminders(targets, request) }
            return apply(.markDone(targets), request, title: Titles.markDone(n), advances: true)
        case .moveToInbox:
            let command: MailCommand
            switch c.location {
            case .system(.trash): command = .untrash(targets)
            case .system(.spam): command = .markNotSpam(targets)
            case .search(let query)?:
                let places = environment?.data.searchPlaces(query) ?? .none
                guard places.trash || places.spam else { command = .moveToInbox(targets); break }
                return moveToInbox(fromSearch: places, targets, request)
            default: command = .moveToInbox(targets)
            }
            return apply(command, request, title: Titles.movedToInbox(n), advances: true)
        case .trash:
            // Why: in Drafts and Scheduled, Delete means the drafts; trashing would skip them and hit the real messages
            if AppRouter.resumesDrafts(c.location) { return deleteDrafts(targets, request) }
            return apply(.trash(targets), request, title: Titles.trashed(n), advances: true)
        case .spam:
            return apply(.markSpam(targets), request, title: Titles.spam(n), advances: true)
        case .notSpam:
            return apply(.markNotSpam(targets), request, title: Titles.notSpam(n), advances: true)
        case .toggleStar:
            if c.targets.allStarred {
                return apply(.unstar(targets), request, title: Titles.unstarred(n), advances: false)
            }
            let changing = Self.changing(targets, request) { $0.isStarred }
            return apply(.star(changing), request, title: Titles.starred(changing.count), advances: false)
        case .toggleRead:
            let state = request.router?.accounts.first { $0.id == c.account } ?? request.router?.active
            let readMark = state?.pendingReadMark(for: targets)
            if c.targets.anyUnread {
                let changing = Self.changing(targets, request) { !$0.isUnread }
                Self.showWaitingMessages(in: changing, request)
                return apply(.markRead(changing), request, title: Titles.read(changing.count), advances: false,
                             after: readMark)
            }
            return apply(.markUnread(targets), request, title: Titles.unread(n), advances: false, after: readMark)
        case .removeLabel:
            guard case .label(let label) = c.location else { return .notHandled }
            let name = labelName(label, account: c.account, router: request.router)
            return apply(.modifyLabels(targets, add: [], remove: [label]), request, title: Titles.removedLabel(name),
                         advances: true)
        case .removeLabelAndDone:
            guard case .label(let label) = c.location else { return .notHandled }
            let name = labelName(label, account: c.account, router: request.router)
            return apply(.modifyLabels(targets, add: [], remove: [label, GmailLabelID("INBOX")]), request,
                         title: Titles.removedLabelAndDone(name), advances: true)
        case .unsnooze, .clearReminder:
            return apply(.unsnooze(targets), request, title: Titles.reminderCancelled(n),
                         advances: c.location == .system(.reminders))
        case .label, .createLabel:
            return present(.labelPicker(targets: targets, mode: .label))
        case .move:
            return present(.labelPicker(targets: targets, mode: .move))
        case .snooze, .remind:
            return present(.remindPicker(targets: targets))
        case .unsubscribe:
            return startUnsubscribe(request)
        case .unsubscribeAndDone:
            return startUnsubscribe(request, then: .markDone)
        case .unsubscribeAndTrash:
            return startUnsubscribe(request, then: .trash)
        case .toggleMute:
            return toggleMute(request)
        case .toggleCheck, .extendSelectionDown, .extendSelectionUp, .checkAll, .clearChecks, .checkFromHere:
            return select(request)
        default:
            return .notHandled
        }
    }

    /// Done in Reminders drops the reminder and leaves the conversation archived. Reminders are ended in groups of
    /// one due time, so each group keeps its undo.
    private func doneWithReminders(_ targets: [ThreadKey], _ request: ActionRequest) -> ActionPerformance {
        let router = request.router
        let list = (router?.accounts.first { $0.id == request.context.account } ?? router?.active)?.list
        var byDue: [Date: [ThreadKey]] = [:]
        var order: [Date] = []
        var single: [[ThreadKey]] = []
        for key in targets {
            guard let row = list?.row(for: key), let due = row.reminderAt ?? row.snoozedUntil else {
                single.append([key])
                continue
            }
            if byDue[due] == nil { order.append(due) }
            byDue[due, default: []].append(key)
        }
        let groups = order.compactMap { byDue[$0] } + single
        let steps = MailSteps.muting(endingSnoozes: groups) { [try await $0.apply(.markDone(targets))] }
        return apply(.clearSnooze(targets), request, title: Titles.markDone(targets.count), advances: true,
                     failure: Titles.failure(.markDone(targets)), steps: steps)
    }

    /// A search that opens Trash or Spam can list conversations from there. Untrash and not-spam reach every such
    /// message in a conversation, so each runs only when the query opens its place; all run under one undo entry.
    private func moveToInbox(fromSearch places: SearchPlaces, _ targets: [ThreadKey],
                             _ request: ActionRequest) -> ActionPerformance {
        var commands: [MailCommand] = []
        if places.trash { commands.append(.untrash(targets)) }
        if places.spam { commands.append(.markNotSpam(targets)) }
        let steps = MailSteps.sequence(commands + [.moveToInbox(targets)])
        return apply(.moveToInbox(targets), request, title: Titles.movedToInbox(targets.count), advances: true,
                     steps: steps)
    }

    /// A plain reminder on several conversations at once. Each one leaves the Inbox until `date`.
    @discardableResult
    public func remind(_ targets: [ThreadKey], at date: Date, host: (any ActionHost)?,
                       source: ActionSource = .palette) -> Task<Void, Never>? {
        guard !targets.isEmpty, !refusesPickedTargets(targets, host: host) else { return nil }
        if let list = heldPlace(targets, host: host) {
            return inPlace(targets, list: list) { [weak self] in self?.remind($0, at: date, host: host, source: source) }
        }
        let request = callbackRequest(.remind, targets: targets, host: host, source: source)
        return task(apply(.snooze(targets, until: date), request, title: reminderTitle(date, kind: .always, count: targets.count),
                          advances: request.context.location != .system(.reminders)))
    }

    @discardableResult
    public func snooze(_ targets: [ThreadKey], until date: Date, host: (any ActionHost)?,
                       source: ActionSource = .palette) -> Task<Void, Never>? {
        remind(targets, at: date, host: host, source: source)
    }

    /// A reminder on one conversation, plain or "only if no one replies". It leaves the Inbox until it is due.
    /// `advancing` false keeps the cursor where it is, for a reminder set by sending rather than by a key.
    @discardableResult
    public func remind(_ thread: ThreadKey, at date: Date, kind: ReminderKind,
                       host: (any ActionHost)?, source: ActionSource = .palette,
                       advancing: Bool = true) -> Task<Void, Never>? {
        let request = callbackRequest(.remind, targets: [thread], host: host, source: source)
        return task(apply(.setReminder(thread, dueAt: date, kind: kind), request,
                          title: reminderTitle(date, kind: kind, count: 1),
                          advances: advancing && request.context.location != .system(.reminders)))
    }

    /// A reminder picked for one conversation from the list: matched with the checks and the place like any pick.
    @discardableResult
    public func remindPicked(_ thread: ThreadKey, at date: Date, kind: ReminderKind,
                             host: (any ActionHost)?) -> Task<Void, Never>? {
        guard !refusesPickedTargets([thread], host: host) else { return nil }
        if let list = heldPlace([thread], host: host) {
            return inPlace([thread], list: list) { [weak self] in
                guard let thread = $0.first else { return nil }
                return self?.remind(thread, at: date, kind: kind, host: host)
            }
        }
        return remind(thread, at: date, kind: kind, host: host)
    }

    private func reminderTitle(_ date: Date, kind: ReminderKind, count: Int) -> LocalizedStringResource {
        let ifNoReply = kind == .ifNoReply
        let title = ReminderItem.isSomeday(date) ? Titles.reminderSomeday(ifNoReply: ifNoReply)
                                                 : Titles.reminderSet(time(date), ifNoReply: ifNoReply)
        return count == 1 ? title : Titles.remindersSet(String(localized: title), count: count)
    }

    @discardableResult
    public func setLabels(_ targets: [ThreadKey], add: [LabelInfo], remove: [LabelInfo],
                          host: (any ActionHost)?) -> Task<Void, Never>? {
        guard !targets.isEmpty, !(add.isEmpty && remove.isEmpty), !refusesPickedTargets(targets, host: host) else {
            return nil
        }
        if let list = heldPlace(targets, host: host) {
            return inPlace(targets, list: list) { [weak self] in self?.setLabels($0, add: add, remove: remove, host: host) }
        }
        let request = callbackRequest(.label, targets: targets, host: host)
        let title: LocalizedStringResource = switch (add.count, remove.count) {
        case (1, 0): Titles.labeled(add[0].displayName)
        case (0, 1): Titles.removedLabel(remove[0].displayName)
        default: "Updated labels"
        }
        return task(apply(.modifyLabels(targets, add: add.map(\.labelID), remove: remove.map(\.labelID)), request,
                          title: title, advances: false))
    }

    @discardableResult
    public func move(_ targets: [ThreadKey], to label: LabelInfo, host: (any ActionHost)?) -> Task<Void, Never>? {
        guard !targets.isEmpty, !refusesPickedTargets(targets, host: host) else { return nil }
        if let list = heldPlace(targets, host: host) {
            return inPlace(targets, list: list) { [weak self] in self?.move($0, to: label, host: host) }
        }
        let request = callbackRequest(.move, targets: targets, host: host)
        return task(apply(.modifyLabels(targets, add: [label.labelID], remove: [GmailLabelID("INBOX")]), request,
                          title: Titles.moved(label.displayName), advances: true))
    }

    @discardableResult
    public func moveToSplit(_ targets: [ThreadKey], split: SplitInfo, label: LabelInfo,
                            host: (any ActionHost)?) -> Task<Void, Never>? {
        guard !targets.isEmpty, !refusesPickedTargets(targets, host: host) else { return nil }
        if let list = heldPlace(targets, host: host) {
            return inPlace(targets, list: list) { [weak self] in self?.moveToSplit($0, split: split, label: label, host: host) }
        }
        let request = callbackRequest(.move, targets: targets, host: host)
        return task(apply(.modifyLabels(targets, add: [label.labelID], remove: [GmailLabelID("INBOX")]), request,
                          title: Titles.moved(split.name), advances: true))
    }

    @discardableResult
    public func moveToPlace(_ place: MovePlace, context: ActionContext, host: (any ActionHost)?) -> Task<Void, Never>? {
        guard let registry = environment?.actions, !refusesPickedTargets(context.selection, host: host) else { return nil }
        let performed = registry.performCount
        guard registry.perform(place.actionID, source: .palette, host: host, context: context),
              registry.performCount > performed else { return nil }
        if let task = registry.lastTask { lastTask = task }
        return registry.lastTask
    }

    @discardableResult
    public func createLabel(named name: String, account: AccountID, applyTo targets: [ThreadKey],
                            host: (any ActionHost)?) -> Task<Void, Never>? {
        guard let commands = environment?.commands, let undo = environment?.undo,
              !refusesPickedTargets(targets, host: host) else { return nil }
        if let list = heldPlace(targets, host: host) {
            return inPlace(targets, list: list) { [weak self] in
                self?.createLabel(named: name, account: account, applyTo: $0, host: host)
            }
        }
        let list = (host as? AppRouter)?.accounts.first { $0.id == account }?.list
        let ticket = list?.applyOptimisticLabel(named: name, to: targets)
        let restore: @MainActor () -> Void = { [weak list] in if let ticket { list?.revertOptimistic(ticket) } }
        let feedback = self.feedback
        let task = Task {
            do {
                try await undo.perform(Titles.createdLabel(name), threads: targets) {
                    try await commands.createLabel(account, name: name, applyTo: targets)
                }
            } catch {
                restore()
                feedback.failed("Couldn't create label \(name)")
            }
        }
        lastTask = task
        return task
    }

    /// Renames one of the user's own labels. Undo renames it back.
    @discardableResult
    public func renameLabel(_ label: LabelInfo, to name: String) -> Task<Void, Never>? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard label.isUserEditable, !clean.isEmpty, clean != label.name,
              let commands = environment?.commands, let undo = environment?.undo else { return nil }
        let feedback = self.feedback
        let task = Task {
            do {
                try await undo.perform(Titles.renamedLabel(clean)) {
                    let result = try await commands.renameLabel(label.account, labelID: label.labelID, to: clean)
                    return result.undo ?? UndoToken(payload: Data(), changesNothing: true)
                }
            } catch {
                feedback.failed(Self.labelEditFailure(error, "rename", label.displayName))
            }
        }
        lastTask = task
        return task
    }

    /// Deletes one of the user's own labels in Gmail. There is no undo: the caller asks first with `LabelEditText`.
    @discardableResult
    public func deleteLabel(_ label: LabelInfo) -> Task<Void, Never>? {
        guard label.isUserEditable, let commands = environment?.commands else { return nil }
        let feedback = self.feedback
        let notices = environment?.notices
        let task = Task {
            do {
                let result = try await commands.deleteLabel(label.account, labelID: label.labelID)
                notices?.post(result.summary, style: .info, duration: NoticeCenter.infoDuration)
            } catch {
                feedback.failed(Self.labelEditFailure(error, "delete", label.displayName))
            }
        }
        lastTask = task
        return task
    }

    static func labelEditFailure(_ error: Error, _ verb: String, _ name: String) -> String {
        switch error as? MailPortError {
        case .conflict: "Couldn't \(verb) label \(name): that name is taken"
        case .reservedLabel: "Mail manages the label \(name); it can't be changed here"
        case .notFound: "The label \(name) is gone"
        default: "Couldn't \(verb) label \(name)"
        }
    }

    @discardableResult
    public func markDone(_ targets: [ThreadKey], host: (any ActionHost)?) -> Task<Void, Never>? {
        guard !targets.isEmpty else { return nil }
        let request = callbackRequest(.markDone, targets: targets, host: host)
        return task(apply(.markDone(targets), request, title: Titles.markDone(targets.count), advances: true,
                          consumesChecks: false))
    }

    func markReadWhenShown(_ key: ThreadKey, shown: [MessageSummary], in state: AccountState) -> Task<Void, Never>? {
        guard let environment, state.reader?.thread == key, shown.contains(where: \.isUnread) else { return nil }
        let newestShown = shown.map(\.date).max() ?? .distantPast
        // Why: marking the conversation read in the store covers every message in it, including ones held behind the
        // new-messages bar; while any are held, only what was shown is read, locally, until the bar is opened
        let holds = state.reader?.pendingMessages.isEmpty == false
        let through = holds ? newestShown : max(newestShown, state.list?.row(for: key)?.lastMessageAt ?? .distantPast)
        guard let commands = environment.commands, !holds else {
            state.markReadLocally(key, through: through)
            return nil
        }
        let command = MailCommand.markRead([key])
        let list = state.list
        let ticket = list?.applyOptimistic(command)
        return Task {
            do {
                _ = try await commands.apply(command)
            } catch {
                if let ticket { list?.revertOptimistic(ticket) }
                Log(.app).notice("mark read on open not applied: \(String(describing: type(of: error)))")
            }
        }
    }

    func apply(_ command: MailCommand, _ request: ActionRequest, title: LocalizedStringResource,
               advances: Bool, failure: String? = nil, steps: MailSteps? = nil,
               consumesChecks: Bool = true, after: Task<Void, Never>? = nil) -> ActionPerformance {
        guard let commands = environment?.commands, let undo = environment?.undo else {
            feedback.refuse(request.id, .unavailable(ActionCatalog.descriptor(request.id)?.title ?? "This action"))
            return .done
        }
        guard !command.threads.isEmpty else { return .notHandled }
        let title = request.source == .intent ? Titles.fromShortcuts(title) : title
        let local = applyLocally(command, request, advances: advances, consumesChecks: consumesChecks)
        let feedback = self.feedback
        let task = Task {
            await after?.value
            await Self.run(command, title: title, undo: undo, commands: commands, feedback: feedback,
                           failure: failure, steps: steps, reopens: local.reopens, onFailure: local.restore)
        }
        return .started(task)
    }

    // Actions that move or relabel every message of the open conversation. While new messages wait behind the reader's
    // bar these would reach mail the user has not seen, so the first press shows them instead.
    // Star is here too: it marks the latest message, which would be the held reply the user has not seen
    static let revealsHeldMessagesFirst: Set<ActionID> = [
        .markDone, .moveToInbox, .trash, .spam, .notSpam, .removeLabel, .removeLabelAndDone, .label, .move,
        .createLabel, .snooze, .unsnooze, .toggleMute, .unsubscribeAndDone, .unsubscribeAndTrash, .toggleStar,
    ]
    // Actions that fall back to the list cursor when nothing is checked
    static let actsOnCursor: Set<ActionID> = revealsHeldMessagesFirst.union([
        .toggleRead, .remind, .clearReminder, .unsubscribe,
    ])
    static let typedSources: Set<ActionSource> = [.keyboard, .menu, .palette, .toolbar]

    /// Refuses an action whose target changed under it: messages held behind the reader's bar, checked conversations
    /// that left the list, or a cursor row another device just removed. It never retargets.
    func refusesUnseenTarget(_ request: ActionRequest) -> Bool {
        guard request.source != .intent, let router = request.router else { return false }
        let c = request.context
        guard let state = router.accounts.first(where: { $0.id == c.account }) ?? router.active else { return false }
        switch c.scope {
        case .reader:
            guard Self.revealsHeldMessagesFirst.contains(request.id), let reader = state.reader,
                  c.selection.contains(reader.thread), !reader.pendingMessages.isEmpty else { return false }
            let count = reader.pendingMessages.count
            reader.showNewMessages()
            notice(count == 1 ? "New message shown. Nothing was changed."
                              : "\(count) new messages shown. Nothing was changed.")
            return true
        case .list, .review:
            guard Self.actsOnCursor.contains(request.id), Self.typedSources.contains(request.source),
                  state.selection.checked.isEmpty, let list = state.list,
                  let cursor = list.cursor, c.selection == [cursor] else { return false }
            if state.selection.checksVanished {
                state.selection.acknowledgeVanishedChecks()
                notice("The checked conversations are no longer here. Nothing was changed.")
                return true
            }
            if list.cursorRecentlyDisplaced {
                notice("That conversation just left the list. Nothing was changed.")
                return true
            }
            return false
        default:
            return false
        }
    }

    /// A picker keeps the targets it opened with. While the list has checks, a pick runs only on exactly those checks,
    /// so it never acts on a set the header no longer shows; while "Select all" loads, it waits like every action.
    func refusesPickedTargets(_ targets: [ThreadKey], host: (any ActionHost)?) -> Bool {
        guard !matchingPlace, let list = listInView(for: targets, host: host) else { return false }
        if list.checkingEverything {
            notice(DisabledReason.stillSelecting.description)
            return true
        }
        let checked = list.selection.checked
        guard !checked.isEmpty, Set(targets) != checked else { return false }
        notice("The checks changed. Nothing was changed.")
        return true
    }

    // Actions that only open a picker; the pick runs later and is matched with the place then
    static let picks: Set<ActionID> = [.label, .move, .createLabel, .snooze, .remind]

    /// The list on screen, when these targets are in its account. While All Inboxes or another account is shown, an
    /// account's list and its checks stay in place out of view, and an action from there is not matched with them.
    private func listInView(for targets: [ThreadKey], host: (any ActionHost)?) -> ThreadListModel? {
        guard let router = host as? AppRouter, !router.isAllInboxesShown, let state = router.active,
              state.mode == .list, let account = targets.first?.account, state.id == account else { return nil }
        return state.list
    }

    /// The list whose whole place "Select all" checked, when these targets are its checks. Pages past the live window
    /// are read again only now and then, so before acting the targets are matched with the place as it is now.
    func heldPlace(_ targets: [ThreadKey], host: (any ActionHost)?) -> ThreadListModel? {
        guard !matchingPlace, let list = listInView(for: targets, host: host), list.holdsEverything,
              !list.selection.checked.isDisjoint(with: targets) else { return nil }
        return list
    }

    /// Runs `body` on the targets still in the place. Those another device or a rule moved out are left alone and
    /// counted in a notice; when the place can't be read, nothing runs.
    func inPlace(_ targets: [ThreadKey], list: ThreadListModel,
                 _ body: @escaping @MainActor ([ThreadKey]) -> Task<Void, Never>?) -> Task<Void, Never> {
        let started = Task { [weak self] in
            let read = await list.placeKeys()
            guard let self else { return }
            let place: Set<ThreadKey>
            switch read {
            case .keys(let keys): place = keys
            case .failed: return notice("Couldn't check the conversations. Nothing was changed.")
            // Why: a place grown past what a hold covers can't be matched; the hold ends with its own notice, and the
            // next action runs on the checks as they are
            case .tooMany: return list.releaseEverything(failed: true)
            }
            // Why: the checks may have changed during the read; the targets were taken from the old ones
            if list.checkingEverything { return notice(DisabledReason.stillSelecting.description) }
            guard list.holdsEverything else { return notice("The checks changed. Nothing was changed.") }
            let kept = targets.filter(place.contains)
            if kept.count < targets.count { notice(Self.leftNotice(targets.count - kept.count)) }
            guard !kept.isEmpty else { return }
            matchingPlace = true
            let task = body(kept)
            matchingPlace = false
            await task?.value
        }
        lastTask = started
        return started
    }

    static func leftNotice(_ count: Int) -> String {
        count == 1 ? "1 conversation had already left and was not changed."
                   : "\(count.formatted()) conversations had already left and were not changed."
    }

    private func notice(_ message: String) {
        environment?.notices.post(message, style: .info, duration: NoticeCenter.infoDuration)
    }

    struct LocalChange {
        let reopens: UndoCoordinator.Entry.Reopen?
        let restore: @MainActor () -> Void
    }

    func applyLocally(_ command: MailCommand, _ request: ActionRequest, advances: Bool,
                      consumesChecks: Bool = true) -> LocalChange {
        let router = request.router
        let state = router?.accounts.first { $0.id == request.context.account } ?? router?.active
        let fromIntent = request.source == .intent
        var checked: [ThreadKey] = []
        // Checks the command leaves alone stay: done on the open conversation is not an action on the checked rows
        if consumesChecks, !fromIntent, let state,
           state.selection.checked.isEmpty || !state.selection.checked.isDisjoint(with: command.threads) {
            checked = state.selection.targets(cursor: nil, in: state.list)
            state.selection.clearChecked()
        }
        var reopens: UndoCoordinator.Entry.Reopen?
        if advances, !fromIntent, let router, let state {
            reopens = Self.advance(past: command.threads, in: state, router: router)
        }
        if let reopens { keepDraft(of: reopens.thread) }
        let list = state?.list
        let ticket = list?.applyOptimistic(command)
        return LocalChange(reopens: reopens) { [weak list, weak router, weak state] in
            if let ticket { list?.revertOptimistic(ticket) }
            if let state, !checked.isEmpty, state.selection.checked.isEmpty { state.selection.restoreChecked(checked) }
            if let reopens, let state { router?.reopen(reopens, in: state) }
        }
    }

    private static func run(_ command: MailCommand, title: LocalizedStringResource,
                            undo: UndoCoordinator, commands: any MailCommanding, feedback: ActionFeedback,
                            failure: String? = nil, steps: MailSteps? = nil, reopens: UndoCoordinator.Entry.Reopen? = nil,
                            onFailure: @MainActor () -> Void = {}) async {
        do {
            try await undo.perform(title, threads: command.threads, via: steps?.undoer(commands), reopens: reopens) {
                if let steps { return try await steps.perform(commands) }
                return try await commands.apply(command)
            }
        } catch {
            onFailure()
            feedback.failed(failure ?? Titles.failure(command)) {
                await run(command, title: title, undo: undo, commands: commands, feedback: feedback,
                          failure: failure, steps: steps)
            }
        }
    }

    /// Runs a failed change again. `command` names it for the toast and the undo entry; the change itself is the
    /// failed one, on the messages it held.
    func retry(_ failure: FailedOperationInfo, as command: MailCommand) async {
        guard let commands = environment?.commands, let undo = environment?.undo else {
            feedback.refuse(.markDone, .unavailable(String(localized: "Retry")))
            return
        }
        do {
            let entry = try await undo.perform(Titles.done(command), threads: command.threads) {
                try await commands.retryFailedOperation(failure.id)
            }
            if entry.token.changesNothing {
                environment?.notices.post(String(localized: "Nothing left to change"), style: .info,
                                          duration: NoticeCenter.infoDuration)
            }
        } catch MailPortError.notFound(_) {
            // Why: the failure is gone: a retry of another failure took it in, or it was retried or dismissed
            // elsewhere. Its notice closes with it, so there is nothing to say
        } catch let error as MailPortError where Self.retryCannotSucceed(error) {
            // Why: the change cannot run again; Retry would fail alike
            feedback.failed(Titles.failure(command))
        } catch {
            feedback.failed(Titles.failure(command)) { [weak self] in await self?.retry(failure, as: command) }
        }
    }

    nonisolated static func retryCannotSucceed(_ error: MailPortError) -> Bool {
        switch error {
        case .notFound, .conflict: true
        default: false
        }
    }

    static func changing(_ targets: [ThreadKey], _ request: ActionRequest,
                         alreadyThere: (ThreadRow) -> Bool) -> [ThreadKey] {
        let router = request.router
        let list = (router?.accounts.first { $0.id == request.context.account } ?? router?.active)?.list
        let changing = targets.filter { key in list?.row(for: key).map(alreadyThere) != true }
        return changing.isEmpty ? targets : changing
    }

    static func showWaitingMessages(in targets: [ThreadKey], _ request: ActionRequest) {
        guard let reader = request.router?.active?.reader, targets.contains(reader.thread) else { return }
        reader.showNewMessages()
    }

    @discardableResult
    static func advance(past targets: [ThreadKey], in state: AccountState,
                        router: AppRouter) -> UndoCoordinator.Entry.Reopen? {
        guard state.mode == .reader, let current = state.reader?.thread, targets.contains(current) else { return nil }
        var shown: ThreadKey?
        if let next = state.neighbor(of: current), !targets.contains(next) {
            state.open(next)
            shown = next
        } else {
            state.closeReader()
        }
        router.setNeedsPersist()
        return UndoCoordinator.Entry.Reopen(thread: current, shown: shown)
    }

    private func present(_ presentation: ActionPresentation) -> ActionPerformance {
        guard let presenter, presenter.canPresent(presentation.kind) else { return .notHandled }
        presenter.present(presentation)
        return .done
    }

    private func startUnsubscribe(_ request: ActionRequest, then followUp: ActionID? = nil) -> ActionPerformance {
        guard let message = request.context.focusedMessage, let environment else { return .notHandled }
        let data = environment.data
        let sender = request.context.senderDomain ?? request.context.sender
        let fromKey = request.source == .keyboard
        let thread = request.context.focusedThread
        let sweep = SenderSweep(address: request.context.sender, account: request.context.account ?? thread?.account,
                                thread: thread, location: request.context.location)
        let task = Task { [weak self] in
            let info: UnsubscribeInfo?
            do { info = try await data.unsubscribeInfo(message) } catch { info = nil }
            guard let self else { return }
            guard let info else {
                self.environment?.notices.post("This message has no unsubscribe link", style: .info,
                                               duration: NoticeCenter.infoDuration)
                return
            }
            switch info {
            case .oneClick(let listHost):
                await self.holdOneClick(message, from: sender ?? listHost, sweep: sweep, then: followUp, request: request)
            case .mailto(let address, let subject):
                _ = self.present(.compose(.mailto(address, subject: subject)))
                if let followUp { await self.clearSender(sweep, followUp, request: request) }
            case .link(let url):
                if fromKey && followUp == nil {
                    self.environment?.notices.postChoice(
                        "This sender's unsubscribe is a web page",
                        NoticeCenter.Choice("Open unsubscribe page") { [weak self] in _ = self?.present(.openURL(url)) },
                        NoticeCenter.Choice("Cancel") {})
                    return
                }
                _ = self.present(.openURL(url))
                if let followUp { await self.clearSender(sweep, followUp, request: request) }
            }
        }
        return .started(task)
    }

    private static func localChange(_ followUp: ActionID?, _ thread: ThreadKey) -> MailCommand {
        followUp == .trash ? .trash([thread]) : .markDone([thread])
    }

    private func clearSender(_ sweep: SenderSweep, _ followUp: ActionID, request: ActionRequest) async {
        if let thread = sweep.thread {
            let title = followUp == .trash ? Titles.trashed(1) : Titles.markDone(1)
            await task(apply(Self.localChange(followUp, thread), request, title: title, advances: true))?.value
        }
        await sweepSender(sweep.others, followUp, host: request.host)
    }

    private func holdOneClick(_ message: MessageKey, from sender: String, sweep: SenderSweep, then followUp: ActionID?,
                              request: ActionRequest) async {
        guard let environment, let commands = environment.commands, let undo = environment.undo else {
            feedback.refuse(.unsubscribe, .unavailable("Unsubscribe"))
            return
        }
        let id = UUID()
        let window = unsubscribeWindow
        let change = sweep.thread.map { Self.localChange(followUp, $0) }
        let local = change.map { applyLocally($0, request, advances: true) }
        let entry: UndoCoordinator.Entry
        do {
            entry = try await undo.perform("Unsubscribing from \(sender)…", threads: change?.threads ?? [],
                                           via: UnsubscribeUndoer(handler: self, id: id, port: commands),
                                           reopens: local?.reopens,
                                           expiresAt: undo.deadline(after: NoticeCenter.seconds(window))) {
                guard let change else { return UndoToken(payload: Data()) }
                return try await commands.apply(change)
            }
        } catch {
            local?.restore()
            feedback.failed("Couldn't unsubscribe from \(sender). Nothing was sent.")
            return
        }
        let sleep = self.sleep
        let host = request.host
        heldUnsubscribes[id] = Task { [weak self, weak host] in
            do { try await sleep(window) } catch { return }
            guard let self, self.heldUnsubscribes.removeValue(forKey: id) != nil else { return }
            await self.sendUnsubscribe(message, undoing: entry, commands: commands, sweep: sweep, then: followUp,
                                       host: host)
        }
    }

    func cancelUnsubscribe(_ id: UUID) {
        guard let held = heldUnsubscribes.removeValue(forKey: id) else {
            guard !canceledUnsubscribes.contains(id) else { return }
            environment?.notices.post("Too late to undo: the unsubscribe request was already sent.", style: .info,
                                      duration: NoticeCenter.infoDuration)
            return
        }
        held.cancel()
        canceledUnsubscribes.insert(id)
        environment?.notices.post("Unsubscribe canceled. Nothing was sent.", style: .info,
                                  duration: NoticeCenter.infoDuration)
    }

    var heldUnsubscribeCount: Int { heldUnsubscribes.count }
    var heldUnsubscribeTasks: [Task<Void, Never>] { Array(heldUnsubscribes.values) }

    private func sendUnsubscribe(_ message: MessageKey, undoing entry: UndoCoordinator.Entry,
                                 commands: any MailCommanding, sweep: SenderSweep, then followUp: ActionID?,
                                 host: (any ActionHost)?) async {
        do {
            try await commands.unsubscribe(message)
        } catch {
            await putBack(entry, commands: commands)
            feedback.failed("Couldn't send the unsubscribe request")
            return
        }
        guard let environment else { return }
        if let followUp {
            environment.notices.post("Unsubscribe request sent", style: .info, duration: NoticeCenter.infoDuration)
            await sweepSender(sweep.others, followUp, host: host)
            return
        }
        await offerCleanup(sweep, host: host)
    }

    private func putBack(_ entry: UndoCoordinator.Entry, commands: any MailCommanding) async {
        guard let undo = environment?.undo else { return }
        undo.discard(entry.id)
        guard !entry.token.payload.isEmpty else { return }
        do { _ = try await commands.undo(entry.token) } catch { return }
        undo.onUndone?(entry)
    }

    static func cleanupMessage(count: Int, capped: Bool, hasAddress: Bool, leftOut: Int = 0) -> String {
        guard hasAddress else { return "Unsubscribe request sent" }
        let number = capped ? "\(count)+" : "\(count)"
        var text = "Unsubscribe request sent. \(number) \(count == 1 ? "conversation" : "conversations") from this sender "
            + "on \(DeviceWording.thisDevice)."
        if leftOut > 0 { text += " Trash leaves out \(leftOut) you're part of." }
        return text
    }

    private func offerCleanup(_ sweep: SenderSweep, host: (any ActionHost)?) async {
        guard let environment else { return }
        let plain = "Unsubscribe request sent"
        guard environment.system.preferences.unsubscribeCleanupOffer else {
            environment.notices.post(plain, style: .info, duration: NoticeCenter.infoDuration)
            return
        }
        let trash = await sweepPlan(sweep, scope: .all)
        guard !trash.targets.isEmpty else {
            environment.notices.post(plain, style: .info, duration: NoticeCenter.infoDuration)
            return
        }
        let archive = await sweepPlan(sweep.others, scope: .inbox)
        func label(_ plan: SweepPlan) -> String { plan.capped ? "\(plan.targets.count)+" : "\(plan.targets.count)" }
        let message = Self.cleanupMessage(count: trash.targets.count + trash.leftOut, capped: trash.capped,
                                          hasAddress: sweep.address != nil, leftOut: trash.leftOut)
        let moveToTrash = NoticeCenter.Choice("Move \(label(trash)) to Trash") { [weak self, weak host] in
            await self?.sweepSender(sweep, .trash, scope: .all, host: host)
        }
        guard !archive.targets.isEmpty else {
            environment.notices.post(message, style: .info, actionTitle: moveToTrash.title,
                                     duration: Self.cleanupOfferDuration, action: moveToTrash.action)
            return
        }
        environment.notices.postChoice(
            message,
            NoticeCenter.Choice("Archive all \(label(archive))") { [weak self, weak host] in
                await self?.sweepSender(sweep.others, .markDone, scope: .inbox, host: host)
            },
            moveToTrash,
            duration: Self.cleanupOfferDuration)
    }

    static let cleanupOfferDuration: Duration = .seconds(12)

    private func select(_ request: ActionRequest) -> ActionPerformance {
        guard let state = request.router?.active, let list = state.list else { return .notHandled }
        switch request.id {
        case .toggleCheck:
            guard let cursor = list.cursor else { return .notHandled }
            state.selection.toggle(cursor)
        case .extendSelectionDown, .extendSelectionUp:
            guard let from = list.cursor else { return .notHandled }
            list.moveCursor(by: request.id == .extendSelectionDown ? 1 : -1)
            guard let to = list.cursor else { return .notHandled }
            state.selection.extend(to: to, from: from, in: list)
        case .checkAll:
            guard !list.rows.isEmpty else { return .notHandled }
            state.selection.checkAll(in: list)
        case .checkFromHere:
            guard !list.rows.isEmpty else { return .notHandled }
            state.selection.checkFromHere(cursor: list.cursor, in: list)
        case .clearChecks:
            let searching = if case .search? = state.location { true } else { state.searchOpen }
            if state.selection.checked.isEmpty, searching {
                environment?.overlays.search.close()
            } else {
                state.selection.clearChecked()
            }
        default:
            return .notHandled
        }
        return .done
    }

    private func callbackRequest(_ id: ActionID, targets: [ThreadKey], host: (any ActionHost)?,
                                 source: ActionSource = .palette) -> ActionRequest {
        var context = (host as? AppRouter)?.contentContext() ?? host?.actionContext() ?? ActionContext()
        context.selection = targets
        context.account = targets.first?.account ?? context.account
        return ActionRequest(id: id, context: context, source: source, host: host)
    }

    func task(_ performance: ActionPerformance) -> Task<Void, Never>? {
        guard case .started(let task) = performance else { return nil }
        lastTask = task
        return task
    }

    private func labelName(_ label: GmailLabelID, account: AccountID?, router: AppRouter?) -> String {
        let state = router?.accounts.first { $0.id == account }
        return state?.labels.first { $0.labelID == label }?.displayName ?? label.rawValue
    }

    func time(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
        style = style.weekday(.abbreviated)
        return date.formatted(style)
    }
}

@MainActor
final class UnsubscribeUndoer: MailUndoing {
    private weak var handler: ThreadActionHandler?
    private let id: UUID
    private let port: any MailUndoing

    init(handler: ThreadActionHandler, id: UUID, port: any MailUndoing) {
        self.handler = handler
        self.id = id
        self.port = port
    }

    nonisolated func undo(_ token: UndoToken) async throws -> UndoToken? {
        await cancel()
        if !token.payload.isEmpty { _ = try await port.undo(token) }
        return nil
    }

    private func cancel() { handler?.cancelUnsubscribe(id) }
}

enum Titles {
    static func markDone(_ n: Int) -> LocalizedStringResource { n == 1 ? "Marked done" : "Marked \(n) conversations done" }
    static func movedToInbox(_ n: Int) -> LocalizedStringResource {
        n == 1 ? "Moved to Inbox" : "Moved \(n) conversations to Inbox"
    }
    static func trashed(_ n: Int) -> LocalizedStringResource { n == 1 ? "Moved to Trash" : "Moved \(n) conversations to Trash" }
    static func spam(_ n: Int) -> LocalizedStringResource { n == 1 ? "Marked as spam" : "Marked \(n) conversations as spam" }
    static func notSpam(_ n: Int) -> LocalizedStringResource { n == 1 ? "Marked not spam" : "Marked \(n) conversations not spam" }
    static func starred(_ n: Int) -> LocalizedStringResource { n == 1 ? "Starred" : "Starred \(n) conversations" }
    static func unstarred(_ n: Int) -> LocalizedStringResource { n == 1 ? "Unstarred" : "Unstarred \(n) conversations" }
    static func read(_ n: Int) -> LocalizedStringResource { n == 1 ? "Marked read" : "Marked \(n) conversations read" }
    static func unread(_ n: Int) -> LocalizedStringResource { n == 1 ? "Marked unread" : "Marked \(n) conversations unread" }
    static func labeled(_ name: String) -> LocalizedStringResource { "Labeled \(name)" }
    static func removedLabel(_ name: String) -> LocalizedStringResource { "Removed label \(name)" }
    static func removedLabelAndDone(_ name: String) -> LocalizedStringResource { "Removed label \(name) and marked done" }
    static func moved(_ name: String) -> LocalizedStringResource { "Moved to \(name)" }
    static func createdLabel(_ name: String) -> LocalizedStringResource { "Created label \(name)" }
    static func renamedLabel(_ name: String) -> LocalizedStringResource { "Renamed label to \(name)" }
    static func reminderSet(_ time: String, ifNoReply: Bool) -> LocalizedStringResource {
        ifNoReply ? "Reminder set for \(time) if no reply" : "Reminder set for \(time)"
    }
    static func remindersSet(_ single: String, count: Int) -> LocalizedStringResource {
        "\(single) on \(count) conversations"
    }
    static func reminderCancelled(_ n: Int) -> LocalizedStringResource {
        n == 1 ? "Reminder cancelled, back in Inbox" : "Reminders cancelled on \(n) conversations, back in Inbox"
    }
    static func fromShortcuts(_ title: LocalizedStringResource) -> LocalizedStringResource {
        "\(String(localized: title)) from Shortcuts"
    }

    static func reminderSomeday(ifNoReply: Bool) -> LocalizedStringResource {
        ifNoReply ? "Reminder set for someday if no reply" : "Reminder set for someday"
    }

    static func done(_ command: MailCommand) -> LocalizedStringResource {
        let n = command.threads.count
        switch command {
        case .markDone: return markDone(n)
        case .moveToInbox, .untrash, .unsnooze: return movedToInbox(n)
        case .trash: return trashed(n)
        case .markSpam: return spam(n)
        case .markNotSpam: return notSpam(n)
        case .star: return starred(n)
        case .unstar: return unstarred(n)
        case .markRead: return read(n)
        case .markUnread: return unread(n)
        case .modifyLabels, .snooze, .clearSnooze, .setReminder, .cancelReminder: return "Changed in Gmail"
        }
    }

    static func failure(_ command: MailCommand) -> String {
        let n = command.threads.count
        let what = n == 1 ? "1 conversation" : "\(n) conversations"
        return switch command {
        case .markDone: "Couldn't mark \(what) done"
        case .trash: "Couldn't move \(what) to Trash"
        case .moveToInbox, .untrash, .unsnooze: "Couldn't move \(what) to Inbox"
        case .markSpam: "Couldn't mark \(what) as spam"
        case .markNotSpam: "Couldn't mark \(what) not spam"
        case .star, .unstar: "Couldn't change the star on \(what)"
        case .markRead, .markUnread: "Couldn't change \(what)"
        case .modifyLabels: "Couldn't change labels on \(what)"
        case .snooze: "Couldn't set the reminder on \(what)"
        case .clearSnooze: "Couldn't cancel the reminder on \(what)"
        case .setReminder: "Couldn't set the reminder"
        case .cancelReminder: "Couldn't cancel the reminder"
        }
    }
}
