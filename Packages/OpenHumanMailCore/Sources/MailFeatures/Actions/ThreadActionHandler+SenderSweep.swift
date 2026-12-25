import Foundation
import MailActions
import MailModel
import OpenHumanCore

struct SenderSweep: Sendable {
    let address: String?
    let account: AccountID?
    let thread: ThreadKey?
    /// Where the unsubscribe was started, for the sweep's action context. The sweep's command does not depend on it.
    var location: MailLocation?

    enum Scope: Sendable {
        case inbox
        case all
    }

    func trashable(_ rows: [ThreadRow]) -> [ThreadKey] {
        guard let sender = address?.lowercased() else { return [] }
        return rows.filter { row in
            !row.isStarred && row.userLabelIDs.isEmpty && row.snoozedUntil == nil && row.reminderAt == nil
                && row.draftCount == 0 && row.scheduledSendAt == nil
                && row.participants.allSatisfy { !$0.isMe && $0.email.lowercased() == sender }
        }.map(\.id)
    }

    var others: SenderSweep { SenderSweep(address: address, account: account, thread: nil, location: location) }

    var query: String? { query(.inbox) }

    func query(_ scope: Scope) -> String? {
        guard let address, !address.isEmpty, !address.contains("\"") else { return nil }
        switch scope {
        case .inbox: return "from:\"\(address)\" in:inbox"
        case .all: return "from:\"\(address)\""
        }
    }
}

extension ThreadActionHandler {
    static let sweepLimit = 500

    struct SweepPlan {
        var targets: [ThreadKey] = []
        var leftOut = 0
        var capped = false
    }

    func sweepTargets(_ sweep: SenderSweep, scope: SenderSweep.Scope, trashing: Bool = false) async -> [ThreadKey] {
        await sweepPlan(sweep, scope: scope, trashing: trashing).targets
    }

    // Why: trash keeps the safety filter (no starred, labelled, replied-to or scheduled conversations) whatever the
    // scope; "Unsubscribe & trash" sweeps the Inbox and used to take a conversation the user was part of
    func sweepPlan(_ sweep: SenderSweep, scope: SenderSweep.Scope, trashing: Bool = false) async -> SweepPlan {
        guard let environment else { return SweepPlan() }
        var plan = SweepPlan()
        if let query = sweep.query(scope), let account = sweep.account {
            do {
                for try await page in environment.data.search(query, accounts: [account], limit: Self.sweepLimit) {
                    let rows = page.hits.map(\.row)
                    plan.capped = rows.count >= Self.sweepLimit
                    plan.targets = scope == .all || trashing ? sweep.trashable(rows) : rows.map(\.id)
                    let taken = Set(plan.targets)
                    plan.leftOut = rows.count { !taken.contains($0.id) && $0.id != sweep.thread }
                    break
                }
            } catch {
                plan = SweepPlan()
            }
        }
        if let thread = sweep.thread, !plan.targets.contains(thread) { plan.targets.append(thread) }
        return plan
    }

    // Why: the sweep runs up to a toast's lifetime after the click; going through the registry would read the place
    // the user is in by then (in Drafts, Delete means the drafts), so it applies its own command
    func sweepSender(_ sweep: SenderSweep, _ action: ActionID, scope: SenderSweep.Scope = .inbox,
                     host: (any ActionHost)?) async {
        let trashing = action == .trash
        let targets = await sweepTargets(sweep, scope: scope, trashing: trashing)
        guard let first = targets.first else { return }
        var context = (host as? AppRouter)?.contentContext() ?? ActionContext()
        context.account = sweep.account ?? first.account
        context.location = sweep.location
        context.selection = targets
        context.focusedThread = first
        let request = ActionRequest(id: action, context: context, source: .toast, host: host)
        let command: MailCommand = trashing ? .trash(targets) : .markDone(targets)
        let title = trashing ? Titles.trashed(targets.count) : Titles.markDone(targets.count)
        await task(apply(command, request, title: title, advances: true))?.value
    }
}
