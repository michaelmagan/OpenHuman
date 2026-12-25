import MailModel

public enum ActionRules {
    public static func availability(_ descriptor: ActionDescriptor, in context: ActionContext) -> ActionAvailability {
        guard isInScope(descriptor, context.scope) else { return .hidden }
        let state = stateRule(descriptor.id, context)
        if state == .hidden { return .hidden }
        // Why: while "Select all" loads, the checks cover part of the place; an action now would not match the header
        if context.selectingEverything, descriptor.target != .none || descriptor.changesMail {
            return .disabled(.stillSelecting)
        }
        if blocksDraftRows(descriptor.id, context.location) { return .disabled(.unavailable(descriptor.title)) }
        if descriptor.changesMail, !context.canWrite { return .disabled(.unavailable(descriptor.title)) }
        switch descriptor.target {
        case .none:
            break
        case .threads:
            if context.selection.isEmpty { return .disabled(.noSelection) }
        case .focusedThread:
            if context.focusedThread == nil { return .disabled(.noSelection) }
            if actsOnOneConversation(descriptor), checksBesidesFocus(context) {
                return .disabled(.needs(action: descriptor.title, context: "nothing else is checked"))
            }
        case .focusedMessage:
            if context.focusedMessage == nil { return .disabled(.other("Open the conversation first")) }
        }
        return state ?? .enabled
    }

    /// Conversations are checked and the cursor row is not the only one. A one-conversation action would act on the
    /// cursor row, not on what the checks show.
    static func checksBesidesFocus(_ c: ActionContext) -> Bool {
        c.checkedCount > 0 && c.selection != [c.focusedThread].compactMap { $0 }
    }

    /// One-conversation actions that change or send mail (`changesMail` covers both), or correct how a conversation
    /// was sorted. The corrections stay usable when writing is off, so they are listed instead of marked `changesMail`.
    static func actsOnOneConversation(_ descriptor: ActionDescriptor) -> Bool {
        if descriptor.changesMail || descriptor.id.classificationSetLabelCategory != nil { return true }
        return [.classificationNotImportant, .classificationMarkImportant, .autoLabelWrong].contains(descriptor.id)
    }

    public static func isInScope(_ descriptor: ActionDescriptor, _ scope: ActionScope) -> Bool {
        descriptor.scopes.contains(scope) || descriptor.scopes.contains(.global)
    }

    public static func title(for descriptor: ActionDescriptor, in context: ActionContext) -> String {
        switch descriptor.id {
        case .toggleStar: context.targets.allStarred ? "Unstar" : "Star"
        case .toggleRead: context.targets.anyUnread ? "Mark read" : "Mark unread"
        case .toggleMute: context.targets.allMuted ? "Unmute" : "Mute"
        case .toggleWaiting: context.location == .system(.sent) ? "Wait for reply" : "Not waiting"
        case .autoLabelWrong: context.targets.autoLabel.map { "Wrong label (not \($0))" } ?? descriptor.title
        case .clearChecks:
            context.checkedCount == 0 && (context.searchOpen || isSearch(context.location)) ? "Close search" : descriptor.title
        case .sendDrafts: context.selection.count > 1 ? "Send \(context.selection.count) drafts…" : "Send draft…"
        case .aiToggleInstantReply:
            context.togglesOn.contains(.aiToggleInstantReply) ? "Stop showing quick replies when replying"
                                                              : "Show quick replies when replying"
        default:
            descriptor.id.accountPosition.flatMap(context.accountTitle(at:)).map { "Switch to \($0)" } ?? descriptor.title
        }
    }

    /// Conversation actions that the Drafts and Scheduled lists refuse: a row there is a draft, and these would
    /// archive, file or mark the Gmail conversation behind it instead.
    public static let draftListBlocked: Set<ActionID> = [
        .markDone, .moveToInbox, .spam, .notSpam, .toggleRead, .toggleMute, .label, .move, .createLabel,
        .removeLabel, .removeLabelAndDone, .snooze, .unsnooze, .remind, .clearReminder,
        .unsubscribe, .unsubscribeAndDone, .unsubscribeAndTrash,
    ]

    public static func isDraftList(_ location: MailLocation?) -> Bool {
        location == .system(.drafts) || location == .system(.scheduled)
    }

    static func blocksDraftRows(_ id: ActionID, _ location: MailLocation?) -> Bool {
        isDraftList(location) && draftListBlocked.contains(id)
    }

    static func isSearch(_ location: MailLocation?) -> Bool {
        if case .search? = location { return true }
        return false
    }

    static func stateRule(_ id: ActionID, _ c: ActionContext) -> ActionAvailability? {
        switch id {
        case .instantIntro:
            return c.scope == .composer ? nil : .disabled(.instantIntroNeedsReply)
        case .undo: return c.canUndo ? nil : .disabled(.nothingToUndo)
        case .redo: return c.canRedo ? nil : .disabled(.nothingToRedo)
        case .moveToInbox: return c.isInInbox ? .hidden : nil
        case .spam: return c.location == .system(.spam) ? .hidden : nil
        case .notSpam: return c.location == .system(.spam) ? nil : .hidden
        case .toggleMute: return c.location == .system(.trash) || c.location == .system(.spam) ? .hidden : nil
        case .toggleWaiting: return c.location == .system(.waiting) || c.location == .system(.sent) ? nil : .hidden
        case .autoLabelWrong: return c.targets.autoLabel == nil ? .hidden : nil
        case .unsnooze, .clearReminder:
            return c.targets.anySnoozed || c.targets.anyReminder || c.location == .system(.reminders) ? nil : .hidden
        case .openDraft:
            return c.targets.anyDraft || c.targets.anyScheduled || c.location == .system(.drafts)
                || c.location == .system(.scheduled) ? nil : .hidden
        case .sendDrafts: return c.location == .system(.drafts) ? nil : .hidden
        case .rescheduleSend, .cancelScheduledSend:
            return c.targets.anyScheduled || c.location == .system(.scheduled) ? nil : .hidden
        case .sendScheduledNow:
            guard c.selection.count <= 1 else { return .hidden }
            return c.targets.anyScheduled || c.location == .system(.scheduled) ? nil : .hidden
        case .removeLabel, .removeLabelAndDone:
            if case .label = c.location { return nil }
            return .hidden
        case .splitFromSearch: return isSearch(c.location) ? nil : .hidden
        case .removeFromSplit:
            if case .split = c.location { return nil }
            return .hidden
        case .alwaysImportantSender, .neverImportant, .notAPitch:
            return c.sender == nil && c.focusedThread != nil ? .disabled(.other("No sender address")) : nil
        case .blockSender, .blockDomain:
            switch c.location {
            case .system(.sent), .system(.drafts), .system(.scheduled), .system(.trash), .system(.spam): return .hidden
            default: break
            }
            if id == .blockSender { return c.sender == nil && c.focusedThread != nil ? .disabled(.other("No sender address")) : nil }
            return c.senderDomain == nil && c.focusedThread != nil ? .disabled(.other("No sender domain")) : nil
        case .alwaysImportantDomain, .neverImportantDomain:
            return c.senderDomain == nil && c.focusedThread != nil ? .disabled(.other("No sender domain")) : nil
        case .clearChecks: return c.checkedCount > 0 || c.searchOpen || isSearch(c.location) ? nil : .hidden
        case .toggleCheck, .extendSelectionDown, .extendSelectionUp, .checkAll, .checkFromHere:
            return c.hasRows ? nil : .disabled(.noSelection)
        default:
            if let position = id.accountPosition {
                return c.accountCount >= 2 && position <= c.accountCount ? nil : .hidden
            }
            return nil
        }
    }
}
