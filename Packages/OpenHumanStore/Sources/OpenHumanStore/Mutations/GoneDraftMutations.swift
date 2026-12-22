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

    // The Gmail copies of this draft found gone while it was still to be sent, if any
    public func goneDraftCheck(_ id: DraftID) throws -> GoneDraftCheck? {
        try read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM drafts WHERE draft_uuid = ?", arguments: [id.rawValue])
                .flatMap { DraftRow($0).goneCheck }
        }
    }

    // An upload looked in the gone copies' threads and found nothing that may be this draft sent elsewhere
    public func markGoneDraftLooked(_ id: DraftID) throws {
        try write { db in try GoneDrafts.setLooked(id.rawValue, in: db) }
    }

    // Why: an upload found a message sent in a gone copy's thread with this draft's subject and recipients, most likely
    // the draft sent from another Gmail client. Created in Gmail again, it would be back in Drafts on every device, where
    // it could be sent a second time. It stays here instead, failed with a warning, its text and dead Gmail ids kept as
    // a send that finds its draft gone leaves them. The user may not have seen this warning (it can arrive while the
    // compose window is open), so it is not a confirmation: the next Send looks again and asks. False when the draft no
    // longer waits on that upload (sent, discarded, being sent, or saved meanwhile)
    public func holdGoneDraftAsSentElsewhere(_ id: DraftID) throws -> Bool {
        try write { db in
            guard let r = try Row.fetchOne(db, sql: "SELECT * FROM drafts WHERE draft_uuid = ?", arguments: [id.rawValue])
            else { return false }
            let row = DraftRow(r)
            guard [.editing, .scheduled, .failed].contains(row.state), row.isDirty else { return false }
            let sets = DraftMutations.unschedule(row).filter { $0.0 != "state" && $0.0 != "last_error" } + [
                ("state", DraftState.failed.rawValue.databaseValue),
                ("last_error", Self.heldAsSentElsewhereError.databaseValue),
                ("synced_version", (row.localVersion + 1).databaseValue),
            ]
            _ = try DraftMutations.bump(row, sets: sets, in: db)
            try DraftMutations.cancelPendingUpserts(of: row, in: db)
            try GoneDrafts.setLooked(row.uuid, in: db)
            return true
        }
    }
}

// The Gmail copies of a draft that were found gone while it was still to be sent. Gmail's own clients (web, phone) send
// a draft under new ids and replace its Message-ID, and the sent copy stays in the draft's thread. Once the draft is
// created in Gmail again, often in a new thread, only the gone copy's thread and the time it was last known to exist
// can lead to such a copy, so the row keeps them until the draft is sent.
public struct GoneDraftCheck: Equatable, Sendable {
    public struct Copy: Equatable, Sendable, Codable {
        // Nil when the gone copy's thread was never known
        public var threadID: String?
        // When the copy was last known to exist, in store millis
        public var seenAt: Int64?
        // An upload already looked in its thread, or the user had already been told this copy was gone
        public var looked: Bool

        public init(threadID: String?, seenAt: Int64?, looked: Bool) {
            self.threadID = threadID
            self.seenAt = seenAt
            self.looked = looked
        }
    }

    public var copies: [Copy]

    // Why: a draft created again and gone again a few times stays cheap to check; the oldest entries go first
    static let limit = 6

    public init(copies: [Copy]) {
        self.copies = copies
    }

    // The threads to look in, oldest first
    public var threadIDs: [GmailThreadID] {
        var seen = Set<String>()
        return copies.compactMap(\.threadID).filter { seen.insert($0).inserted }.map { GmailThreadID($0) }
    }

    // A gone copy's thread was never known, so there is a place no look can reach
    public var threadUnknown: Bool { copies.contains { $0.threadID == nil } }

    // The earliest time a gone copy was last known to exist; nil when any of those times is unknown
    public var earliestSeen: Date? {
        var earliest: Int64?
        for copy in copies {
            guard let seen = copy.seenAt else { return nil }
            earliest = min(earliest ?? seen, seen)
        }
        return earliest.map { MailStore.storeDate(millis: $0) }
    }

    // The copies no upload has looked for yet
    public var unlooked: GoneDraftCheck { GoneDraftCheck(copies: copies.filter { !$0.looked }) }

    init?(json: String?) {
        guard let json, let copies = try? JSONDecoder().decode([Copy].self, from: Data(json.utf8)), !copies.isEmpty
        else { return nil }
        self.copies = copies
    }

    var json: String? {
        guard !copies.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(copies)).map { String(decoding: $0, as: UTF8.self) }
    }
}

extension MailStore {
    // Why: a copy sent from another Gmail client is dated by Gmail's clock. `SentElsewhere` allows 2 minutes before the
    // time the draft was last seen, which covers a time Gmail gave. A time taken from this Mac's clock (when an upload
    // or a drafts listing was sent, or a send's check started) may be minutes off, and missing the copy sends a second
    // one, so it is taken this much earlier again: 5 minutes in all
    public static let localClockAllowanceMillis: Int64 = 180_000

    // A time from this Mac's clock, made comparable with Gmail's dates as above
    public static func seenByLocalClock(_ millis: Int64?) -> Int64? {
        millis.map { $0 - localClockAllowanceMillis }
    }

    public static func seenByLocalClock(_ date: Date) -> Date {
        date.addingTimeInterval(-Double(localClockAllowanceMillis) / 1000)
    }
}

enum GoneDrafts {
    // Why: a draft whose unsynced change is only its schedule (Cancel schedule then Undo, Reschedule, a send undone)
    // has the text Gmail last had. Its Gmail copy being gone means another device sent or deleted it, and creating it
    // again with the schedule put back would send it a second time. Edited text is worth keeping, but never with a
    // schedule that could send it on its own. A copy that may have been sent from another Gmail client is recorded on
    // the row (`GoneDraftCheck`): the upload looks for it before creating the draft again, and every send looks for it
    // before sending, until one is sent.
    static func settle(_ row: DraftRow, in db: Database) throws -> MailStore.GoneGmailDraft {
        guard [.editing, .scheduled, .failed, .sending].contains(row.state), row.isDirty else { return .notDirty }
        // Why: the user was already told this draft is gone and acted on it anyway (scheduled it again, saved it):
        // it is created again as they left it, schedule included, and is not reported as gone a second time. Its sends
        // still look for a copy sent elsewhere
        if row.goneAcknowledged {
            try markGone(row, looked: true, in: db)
            try lookForSentElsewhere(row.uuid, in: db)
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
            try markGone(row, looked: false, in: db)
            try lookForSentElsewhere(row.uuid, in: db)
            return .recreate(unscheduled: false)
        }
        let sets = DraftMutations.unschedule(row).filter { $0.0 != "last_error" }
            + [("last_error", MailStore.goneDraftUnscheduledError.databaseValue)]
        _ = try DraftMutations.bump(row, sets: sets, in: db)
        try markGone(row, looked: false, in: db)
        return .recreate(unscheduled: true)
    }

    // Records the row's Gmail copy, which was just found gone. `looked`: nothing is to look for it before the draft is
    // created again (the user was already told it is gone, or a send looked just now)
    static func markGone(_ row: DraftRow, looked: Bool, in db: Database) throws {
        let copy = GoneDraftCheck.Copy(threadID: row.gmailThreadID, seenAt: try lastSeen(row, in: db), looked: looked)
        var check = row.goneCheck ?? GoneDraftCheck(copies: [])
        if let index = check.copies.lastIndex(where: { $0.threadID == copy.threadID }),
           !check.copies[index].looked || looked {
            // The same gone copy settled again (an upload retried, or a drafts sync got there first), or another one
            // in the same thread that nothing has looked for yet: the earlier time keeps both
            check.copies[index].looked = check.copies[index].looked || looked
            check.copies[index].seenAt = [check.copies[index].seenAt, copy.seenAt].compactMap { $0 }.min()
        } else {
            check.copies = Array((check.copies + [copy]).suffix(GoneDraftCheck.limit))
        }
        try db.execute(sql: "UPDATE drafts SET gone_check_json = ? WHERE draft_uuid = ?", arguments: [check.json, row.uuid])
    }

    static func setLooked(_ uuid: String, in db: Database) throws {
        guard let r = try Row.fetchOne(db, sql: "SELECT * FROM drafts WHERE draft_uuid = ?", arguments: [uuid]),
              var check = DraftRow(r).goneCheck else { return }
        for index in check.copies.indices { check.copies[index].looked = true }
        try db.execute(sql: "UPDATE drafts SET gone_check_json = ? WHERE draft_uuid = ?", arguments: [check.json, uuid])
    }

    // The latest time the row's current Gmail copy was known to exist: an upload or drafts sync that saw it (this
    // Mac's clock, so taken earlier by `seenByLocalClock`), the date Gmail gave its message, or a send's check that
    // found it (already taken that way)
    static func lastSeen(_ row: DraftRow, in db: Database) throws -> Int64? {
        var times = [MailStore.seenByLocalClock(row.gmailSeenAt)]
        if let message = row.gmailMessageID {
            times.append(try Int64.fetchOne(db, sql: """
                SELECT internal_date FROM messages WHERE account_id = ? AND gmail_message_id = ?
                """, arguments: [row.account, message]))
        }
        if let op = try SendMutations.liveSendOp(for: row.uuid, in: db) {
            times.append(try MailStore.sendProgress(op, in: db).draftSeenAt.map { MailStore.storeMillis($0) })
        }
        return times.compactMap { $0 }.max()
    }

    // Why: a send waiting on this upload looks in the gone copies' threads before sending the copy created now, not in
    // the thread Gmail gives the new copy
    static func lookForSentElsewhere(_ uuid: String, in db: Database) throws {
        guard let op = try SendMutations.liveSendOp(for: uuid, in: db),
              let r = try Row.fetchOne(db, sql: "SELECT * FROM drafts WHERE draft_uuid = ?", arguments: [uuid]),
              let check = DraftRow(r).goneCheck else { return }
        var progress = try MailStore.sendProgress(op, in: db)
        progress.lookForSentElsewhere(check)
        try MailStore.storeSendProgress(progress, op: op, in: db)
    }
}
