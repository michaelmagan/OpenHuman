import MailActions
import MailFeatures
import MailModel
import SwiftUI

struct RowMenuEntry: Identifiable {
    enum Kind: Hashable {
        case action(ActionID)
        case markVIP
    }

    let kind: Kind
    let title: String
    let symbol: String
    var isDestructive = false
    var isEnabled = true

    var id: String {
        switch kind {
        case .action(let id): id.rawValue
        case .markVIP: "vip.mark"
        }
    }
}

struct RowMenuModel {
    var reply: [RowMenuEntry] = []
    var drafts: [RowMenuEntry] = []
    var organize: [RowMenuEntry] = []
    var state: [RowMenuEntry] = []
    var importance: [RowMenuEntry] = []
    var sender: [RowMenuEntry] = []
    var splits: [RowMenuEntry] = []
    var danger: [RowMenuEntry] = []
}

extension PhoneMail {
    /// The long-press menu for `keys`, from the action catalog: what the registry hides is left out and what it
    /// disables is shown dimmed.
    func rowMenu(for keys: [ThreadKey]) -> RowMenuModel {
        guard let first = keys.first else { return RowMenuModel() }
        let context = triageContext(for: keys)
        let count = keys.count
        func entries(_ ids: [ActionID]) -> [RowMenuEntry] {
            ids.compactMap { id in
                let availability = environment.actions.availability(id, host: router, context: context)
                guard availability != .hidden, !(id == .remind && count > 1), let look = Self.menuLook(id, context: context) else { return nil }
                return RowMenuEntry(kind: .action(id), title: look.title, symbol: look.symbol,
                                    isDestructive: look.isDestructive, isEnabled: availability.isEnabled)
            }
        }
        _ = environment.overlays
        var menu = RowMenuModel()
        menu.reply = count == 1 ? entries([.reply, .replyAll, .forward]) : []
        menu.drafts = entries([.openDraft, .sendDrafts, .sendScheduledNow, .rescheduleSend, .cancelScheduledSend])
        menu.organize = entries([.markDone, .moveToInbox, .snooze, .unsnooze, .remind, .clearReminder, .label, .move,
                                 .removeLabel])
        menu.state = entries([.toggleStar, .toggleRead, .toggleMute])
        menu.importance = entries([.moveToImportant, .moveToOther, .alwaysImportantSender, .alwaysImportantDomain,
                                   .neverImportant, .neverImportantDomain, .removeFromSplit, .explainPlacement])
        if count > 1 { menu.importance.removeAll { $0.kind == .action(.explainPlacement) } }
        menu.sender = entries([.unsubscribe, .unsubscribeAndDone, .unsubscribeAndTrash, .blockSender, .blockDomain])
        if count == 1, !isVIPSender(of: first), threadRow(first)?.participants.contains(where: { !$0.isMe }) == true,
           environment.importance != nil, !isDraftLocation {
            menu.sender.append(RowMenuEntry(kind: .markVIP, title: "Mark sender as VIP", symbol: "star.circle"))
        }
        menu.splits = splitEntries(entries, context: context)
        menu.danger = entries([.spam, .notSpam, .trash])
        return menu
    }

    private var isDraftLocation: Bool { AppRouter.resumesDrafts(active?.location) }

    private func splitEntries(_ entries: ([ActionID]) -> [RowMenuEntry], context: ActionContext) -> [RowMenuEntry] {
        var result: [RowMenuEntry] = []
        if context.account != nil, !isDraftLocation {
            result.append(RowMenuEntry(kind: .action(.addToSplit), title: "Add to split", symbol: "rectangle.split.3x1"))
        }
        return result + entries([.addNewslettersSplit])
    }

    func performEntry(_ entry: RowMenuEntry, on keys: [ThreadKey]) {
        switch entry.kind {
        case .action(let id): runTriage(id, on: keys)
        case .markVIP: if let key = keys.first { markVIP(key) }
        }
    }

    static func menuLook(_ id: ActionID, context: ActionContext) -> (title: String, symbol: String, isDestructive: Bool)? {
        let inDrafts = AppRouter.resumesDrafts(context.location)
        switch id {
        case .reply: return ("Reply", "arrowshape.turn.up.left", false)
        case .replyAll: return ("Reply all", "arrowshape.turn.up.left.2", false)
        case .forward: return ("Forward", "arrowshape.turn.up.right", false)
        case .openDraft: return ("Edit draft", "square.and.pencil", false)
        case .sendDrafts: return (context.selection.count > 1 ? "Send \(context.selection.count) drafts" : "Send draft",
                                  "paperplane", false)
        case .sendScheduledNow: return ("Send now", "paperplane", false)
        case .rescheduleSend: return ("Reschedule", "calendar.badge.clock", false)
        case .cancelScheduledSend: return ("Cancel send", "calendar.badge.minus", false)
        case .markDone: return ("Done", "checkmark", false)
        case .moveToInbox: return ("Move to Inbox", "tray.and.arrow.down", false)
        case .snooze: return ("Remind me", "clock", false)
        case .unsnooze: return ("Unsnooze", "clock.badge.xmark", false)
        case .remind: return ("Remind if no reply", "bell", false)
        case .clearReminder: return ("Clear reminder", "bell.slash", false)
        case .label: return ("Label", "tag", false)
        case .move: return ("Move to…", "folder", false)
        case .removeLabel: return ("Remove label", "tag.slash", false)
        case .toggleStar: return (context.targets.allStarred ? "Unstar" : "Star",
                                  context.targets.allStarred ? "star.slash" : "star", false)
        case .toggleRead: return (context.targets.anyUnread ? "Mark read" : "Mark unread",
                                  context.targets.anyUnread ? "envelope.open" : "envelope.badge", false)
        case .toggleMute: return (context.targets.allMuted ? "Unmute" : "Mute",
                                  context.targets.allMuted ? "speaker" : "speaker.slash", false)
        case .moveToImportant: return ("Move to Important", "exclamationmark.bubble", false)
        case .moveToOther: return ("Move to Other", "tray", false)
        case .alwaysImportantSender: return ("Always important from sender", "arrow.up.circle", false)
        case .alwaysImportantDomain: return ("Always important from domain", "arrow.up.circle", false)
        case .neverImportant: return ("Never important from sender", "arrow.down.circle", false)
        case .neverImportantDomain: return ("Never important from domain", "arrow.down.circle", false)
        case .removeFromSplit: return ("Remove sender from this split", "minus.rectangle", false)
        case .explainPlacement: return ("Why is this here?", "questionmark.circle", false)
        case .unsubscribe: return ("Unsubscribe", "envelope.badge.shield.half.filled", false)
        case .unsubscribeAndDone: return ("Unsubscribe and mark done", "envelope.badge.shield.half.filled", false)
        case .unsubscribeAndTrash: return ("Unsubscribe and trash", "envelope.badge.shield.half.filled", true)
        case .blockSender: return ("Block sender", "nosign", true)
        case .blockDomain: return ("Block domain", "nosign", true)
        case .addNewslettersSplit: return ("Add Newsletters split", "newspaper", false)
        case .spam: return ("Report spam", "exclamationmark.octagon", true)
        case .notSpam: return ("Not spam", "checkmark.shield", false)
        case .trash: return (inDrafts ? "Delete draft" : "Trash", "trash", true)
        default: return nil
        }
    }
}

/// The content of a row's long-press menu and of the bulk bar's "more" menu.
struct RowMenuContent: View {
    let phone: PhoneMail
    let keys: [ThreadKey]
    var offersSelect = false

    var body: some View {
        let menu = phone.rowMenu(for: keys)
        if offersSelect {
            Button("Select", systemImage: "checkmark.circle") { phone.beginSelecting(with: keys.first) }
        }
        group(menu.reply)
        group(menu.drafts)
        group(menu.organize)
        group(menu.state)
        if !menu.importance.isEmpty {
            Menu("Importance", systemImage: "exclamationmark.bubble") { ForEach(menu.importance, content: button) }
        }
        if !menu.sender.isEmpty {
            Menu("Sender", systemImage: "person.crop.circle") { ForEach(menu.sender, content: button) }
        }
        if !menu.splits.isEmpty {
            Menu("Split", systemImage: "rectangle.split.3x1") { ForEach(menu.splits, content: button) }
        }
        group(menu.danger)
    }

    @ViewBuilder
    private func group(_ entries: [RowMenuEntry]) -> some View {
        if !entries.isEmpty {
            Section { ForEach(entries, content: button) }
        }
    }

    private func button(_ entry: RowMenuEntry) -> some View {
        Button(entry.title, systemImage: entry.symbol, role: entry.isDestructive ? .destructive : nil) {
            phone.performEntry(entry, on: keys)
        }
        .disabled(!entry.isEnabled)
    }
}
