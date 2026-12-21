import Foundation
import GRDB
import OpenHumanCore

// A draft whose scheduled send (or send) a store write stopped, and the error it was left with, for a notice
public struct StoppedDraftSend: Equatable, Sendable {
    public let draft: DraftID
    public let error: String

    public init(draft: DraftID, error: String) {
        self.draft = draft
        self.error = error
    }
}

extension MailStore {
    // What became of a draft with unsynced changes whose Gmail copy is gone
    public enum GoneGmailDraft: Equatable, Sendable {
        // The draft is synced, or no longer one that uploads: the caller treats it as an unchanged draft
        case notDirty
        // Only its schedule or review state changed here since the last sync, so another device most likely sent or
        // deleted it. It is kept as a failed draft without a schedule and nothing is created in Gmail.
        // `stoppedASend` when it was scheduled or being sent
        case kept(stoppedASend: Bool)
        // The text changed here: it is created in Gmail again. `unscheduled` when its schedule was cleared first, so
        // the new copy never sends on its own
        case recreate(unscheduled: Bool)
    }

    // The error a draft is left with when its Gmail copy was gone, it was created again for edits made here, and its
    // schedule was cleared
    public static let goneDraftUnscheduledError =
        "The Gmail draft was gone, so your edits were saved as a new draft and its schedule was cleared. It may have been sent elsewhere. Check Sent before sending it."

    // Called when Gmail no longer has the draft an upload of unsynced changes went to
    public func settleGoneGmailDraft(_ id: DraftID) throws -> GoneGmailDraft {
        try write { db in
            guard let r = try Row.fetchOne(db, sql: "SELECT * FROM drafts WHERE draft_uuid = ?", arguments: [id.rawValue])
            else { return .notDirty }
            return try GoneDrafts.settle(DraftRow(r), in: db)
        }
    }
}

enum GoneDrafts {
    // Why: a draft whose unsynced change is only its schedule (Cancel schedule then Undo, Reschedule, a send undone)
    // has the text Gmail last had. Its Gmail copy being gone means another device sent or deleted it, and creating it
    // again with the schedule put back would send it a second time. Edited text is worth keeping in Gmail, but never
    // with a schedule that could send it on its own.
    static func settle(_ row: DraftRow, in db: Database) throws -> MailStore.GoneGmailDraft {
        guard [.editing, .scheduled, .failed, .sending].contains(row.state), row.isDirty else { return .notDirty }
        // Why: the user was already told this draft is gone and acted on it anyway (scheduled it again, saved it):
        // it is created again as they left it, schedule included, and is not reported as gone a second time
        if row.goneAcknowledged {
            try lookForSentElsewhere(row, in: db)
            return .recreate(unscheduled: false)
        }
        let scheduled = row.state == .scheduled || row.sendAt != nil
            || DraftMutations.withoutSendAt(row.headers).count != row.headers.count
        if row.contentUnchangedSinceSync {
            // The dead Gmail ids stay, so "Send again" first looks for a sent copy, as after a send that found it gone
            let sets = DraftMutations.unschedule(row).filter { $0.0 != "state" && $0.0 != "last_error" } + [
                ("state", DraftState.failed.rawValue.databaseValue),
                ("last_error", MailStore.gmailDraftGoneSendError.databaseValue),
                ("synced_version", (row.localVersion + 1).databaseValue),
            ]
            _ = try DraftMutations.bump(row, sets: sets, in: db)
            try DraftMutations.cancelPendingUpserts(of: row, in: db)
            return .kept(stoppedASend: scheduled || row.state == .sending)
        }
        guard scheduled, row.state != .sending else {
            try lookForSentElsewhere(row, in: db)
            return .recreate(unscheduled: false)
        }
        let sets = DraftMutations.unschedule(row).filter { $0.0 != "last_error" }
            + [("last_error", MailStore.goneDraftUnscheduledError.databaseValue)]
        _ = try DraftMutations.bump(row, sets: sets, in: db)
        return .recreate(unscheduled: true)
    }

    // Why: the copy that is gone may have been sent from another Gmail client, under ids this Mac never learns. A send
    // waiting on this upload looks for it in the thread before sending the copy created now
    static func lookForSentElsewhere(_ row: DraftRow, in db: Database) throws {
        guard let op = try SendMutations.liveSendOp(for: row.uuid, in: db) else { return }
        var progress = try MailStore.sendProgress(op, in: db)
        guard !progress.checkSentElsewhere else { return }
        progress.checkSentElsewhere = true
        try MailStore.storeSendProgress(progress, op: op, in: db)
    }
}
