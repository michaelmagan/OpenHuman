import Foundation
import GRDB
import OpenHumanCore

public struct ReminderCacheRow: Hashable, Sendable {
    public var ref: ThreadRef
    public var labelName: String
    public var wakeAt: Date
    public var stampLabelCount: Int
    public var inInbox: Bool
    public var hasPendingOps: Bool

    // generated-init: Tools/ci/gen-public-inits.py
    public init(
        ref: ThreadRef,
        labelName: String,
        wakeAt: Date,
        stampLabelCount: Int,
        inInbox: Bool,
        hasPendingOps: Bool
    ) {
        self.ref = ref
        self.labelName = labelName
        self.wakeAt = wakeAt
        self.stampLabelCount = stampLabelCount
        self.inInbox = inInbox
        self.hasPendingOps = hasPendingOps
    }
    // end generated-init
}

public struct ReminderMessageFacts: Hashable, Sendable {
    public var gmailID: GmailMessageID
    public var mid: Int64
    public var internalDate: Int64
    public var isDraft: Bool
    public var inTrash: Bool
    public var inSpam: Bool
    public var isFromMe: Bool
    public var fromEmail: String
    public var labelIDs: [String]
    /// The message carries a calendar invite or response (known once its body was read).
    public var hasCalendarInvite: Bool

    // generated-init: Tools/ci/gen-public-inits.py
    public init(
        gmailID: GmailMessageID,
        mid: Int64,
        internalDate: Int64,
        isDraft: Bool,
        inTrash: Bool,
        inSpam: Bool,
        isFromMe: Bool,
        fromEmail: String,
        labelIDs: [String],
        hasCalendarInvite: Bool = false
    ) {
        self.gmailID = gmailID
        self.mid = mid
        self.internalDate = internalDate
        self.isDraft = isDraft
        self.inTrash = inTrash
        self.inSpam = inSpam
        self.isFromMe = isFromMe
        self.fromEmail = fromEmail
        self.labelIDs = labelIDs
        self.hasCalendarInvite = hasCalendarInvite
    }
    // end generated-init
}

extension MailStore {
    /// Every live label reminder of the account, Someday included, earliest first.
    public func activeReminderRows(account: AccountID) throws -> [ReminderCacheRow] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT s.tid, s.gmail_thread_id, s.wake_at, s.label_name, s.stamp_label_count, t.in_inbox,
                       EXISTS (SELECT 1 FROM pending_op_messages pom JOIN pending_operations o ON o.op_id = pom.op_id
                               JOIN messages m ON m.mid = pom.mid
                               WHERE m.tid = s.tid AND o.status IN ('pending', 'in_flight')) AS busy
                FROM snoozes s JOIN threads t ON t.tid = s.tid
                WHERE s.account_id = ? AND s.status = 'active' AND s.wake_at IS NOT NULL AND s.label_name IS NOT NULL
                ORDER BY s.wake_at, s.tid
                """, arguments: [account.rawValue]).map { r in
                ReminderCacheRow(ref: ScheduleRows.ref(account: account.rawValue, tid: r["tid"], gmailThreadID: r["gmail_thread_id"]),
                                 labelName: r["label_name"], wakeAt: ScheduleRows.date(r["wake_at"]),
                                 stampLabelCount: r["stamp_label_count"], inInbox: r["in_inbox"], hasPendingOps: r["busy"])
            }
        }
    }

    /// The account's address and its send-as aliases, lowercased.
    public func ownAddresses(account: AccountID) throws -> Set<String> {
        try read { db in try ThreadAggregator.myAddresses(account: account.rawValue, in: db) }
    }

    public func reminderMessageFacts(_ ref: ThreadRef) throws -> [ReminderMessageFacts] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT gmail_message_id, mid, internal_date, is_draft, in_trash, in_spam, is_from_me, from_email, label_ids,
                       has_calendar_invite
                FROM messages WHERE tid = ? AND account_id = ? ORDER BY internal_date, mid
                """, arguments: [ref.rowID.rawValue, ref.accountID.rawValue]).map { r in
                ReminderMessageFacts(gmailID: GmailMessageID(r["gmail_message_id"] as String), mid: r["mid"],
                                     internalDate: r["internal_date"], isDraft: r["is_draft"], inTrash: r["in_trash"],
                                     inSpam: r["in_spam"], isFromMe: r["is_from_me"],
                                     fromEmail: (r["from_email"] as String?) ?? "",
                                     labelIDs: Labels.split(r["label_ids"]).sorted(),
                                     hasCalendarInvite: r["has_calendar_invite"])
            }
        }
    }

    /// Returns the thread: removes the reminder's stamps and markers, adds INBOX (and UNREAD when the user asks for
    /// it) and the "Reminder" marker to the given messages, and raises the thread to the top.
    public func fireReminderLabels(_ thread: ThreadRef, removeNames: [String], messageIDs: [GmailMessageID],
                                   now: Date) throws -> ActionReceipt {
        try write { db in
            var add = try Self.snoozeMarkUnread(in: db) ? ["INBOX", "UNREAD"] : ["INBOX"]
            add.append(OHGmailLabels.reminderReturned)
            let t = Self.storeMillis(now)
            return try Self.reminderLabels(thread, removeNames: Self.withMarkers(removeNames), add: add,
                                           messageIDs: messageIDs, boostAt: t, notBefore: t, requireRemoval: true, in: db)
        }
    }

    /// Ends a reminder without the "Reminder" marker: removes its stamps and markers and, when a reply brought the
    /// thread back, makes sure those messages are in the Inbox.
    public func cancelReminderLabels(_ thread: ThreadRef, removeNames: [String], messageIDs: [GmailMessageID],
                                     addInbox: Bool) throws -> ActionReceipt {
        try write { db in
            try Self.reminderLabels(thread, removeNames: Self.withMarkers(removeNames), add: addInbox ? ["INBOX"] : [],
                                    messageIDs: messageIDs, boostAt: nil, notBefore: 0, requireRemoval: true, in: db)
        }
    }

    /// Takes automated messages that Gmail put in the Inbox back out, so the reminder keeps the thread hidden.
    public func rehideReminderMessages(_ thread: ThreadRef, messageIDs: [GmailMessageID]) throws -> ActionReceipt {
        try write { db in
            try Self.reminderLabels(thread, removeNames: ["INBOX"], add: [], messageIDs: messageIDs, boostAt: nil,
                                    notBefore: 0, requireRemoval: true, in: db)
        }
    }

    static func withMarkers(_ names: [String]) -> [String] {
        var out = names
        for marker in [OHGmailLabels.reminder, OHGmailLabels.snoozed] where !out.contains(marker) { out.append(marker) }
        return out
    }

    /// A scheduler label change on exact messages. Labels that do not exist yet (the "Reminder" marker on a first
    /// fire) are created first, and the change waits for them.
    static func reminderLabels(_ thread: ThreadRef, removeNames: [String], add: [String], messageIDs: [GmailMessageID],
                               boostAt: Int64?, notBefore: Int64, requireRemoval: Bool,
                               in db: Database) throws -> ActionReceipt {
        try requireWritableAccount(thread.accountID, in: db)
        let a = thread.accountID.rawValue
        let index = try LabelIndex.load(account: a, in: db)
        var remove: [String] = []
        // Why: system labels (INBOX, UNREAD) are their own keys even before the label list is synced
        func key(_ name: String) -> String? { index.resolve(name) ?? (name.contains("/") ? nil : name) }
        for name in removeNames { if let k = key(name), !remove.contains(k) { remove.append(k) } }
        var seen = Set<String>()
        let ids = messageIDs.map(\.rawValue).filter { seen.insert($0).inserted }
        var targets: [OpTarget] = []
        for id in ids {
            if let r = try Row.fetchOne(db, sql: """
                SELECT mid, tid, label_ids FROM messages WHERE account_id = ? AND gmail_message_id = ? AND tid = ?
                """, arguments: [a, id, thread.rowID.rawValue]) {
                targets.append(OpTarget(mid: r["mid"], tid: r["tid"], gmailID: id, labels: Labels.split(r["label_ids"])))
            }
        }
        guard !targets.isEmpty else { return ActionReceipt(operationIDs: []) }
        if requireRemoval, !targets.contains(where: { !$0.labels.isDisjoint(with: remove) }) {
            return ActionReceipt(operationIDs: [])
        }
        var addKeys: [String] = [], addNames: [String] = []
        for name in add {
            if let k = key(name) { addKeys.append(k) } else { addNames.append(name) }
        }
        var ops: [OperationID] = []
        var dependsOn: Int64?
        for name in addNames {
            let (id, inserted) = try SnoozeMutations.ensureCreateLabel(name, account: a, origin: .scheduler, after: dependsOn,
                                                                     in: db)
            if inserted { ops.append(OperationID(rawValue: id)) }
            dependsOn = id
        }
        let op = try OpWriter.modifyLabels(account: a, targets: targets, add: addKeys, remove: remove, addNames: addNames,
                                           origin: .scheduler, coalesce: false, dependsOn: dependsOn, notBefore: notBefore,
                                           in: db)
        ops.append(OperationID(rawValue: op))
        if let boostAt { try boost(tids: [thread.rowID.rawValue], at: boostAt, in: db) }
        try LabelOverlay.recompute(mids: Set(targets.map(\.mid)), in: db)
        try ThreadAggregator.refresh(tids: [thread.rowID.rawValue], in: db)
        return ActionReceipt(operationIDs: ops, undo: nil)
    }

    /// Removes the "Reminder" marker from threads that left the Inbox outside OpenHuman (archived in Gmail web).
    public func tidyReturnedLabels(account: AccountID, limit: Int) throws -> Int {
        try write { db in
            let a = account.rawValue
            guard let key = try ThreadActions.returnedKey(account: a, in: db) else { return 0 }
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.mid, m.tid, m.gmail_message_id, m.label_ids FROM messages m JOIN threads t ON t.tid = m.tid
                WHERE m.account_id = ? AND t.in_inbox = 0 AND (',' || m.label_ids || ',') LIKE ('%,' || ? || ',%')
                  AND NOT EXISTS (SELECT 1 FROM pending_op_messages pom JOIN pending_operations o ON o.op_id = pom.op_id
                                  WHERE pom.mid = m.mid AND o.status IN ('pending', 'in_flight'))
                ORDER BY m.tid LIMIT ?
                """, arguments: [a, key, max(limit, 0)])
            let targets = rows.map { r in
                OpTarget(mid: r["mid"], tid: r["tid"], gmailID: r["gmail_message_id"], labels: Labels.split(r["label_ids"]))
            }.filter { $0.labels.contains(key) }
            guard !targets.isEmpty else { return 0 }
            _ = try OpWriter.modifyLabels(account: a, targets: targets, add: [], remove: [key], origin: .scheduler,
                                          coalesce: false, in: db)
            try LabelOverlay.recompute(mids: Set(targets.map(\.mid)), in: db)
            try ThreadAggregator.refresh(tids: Set(targets.map(\.tid)), in: db)
            return Set(targets.map(\.tid)).count
        }
    }

    /// Gmail's labels, as last synced, over every message of the threads that hold these messages.
    public func threadServerLabelIDs(account: AccountID, messages ids: [GmailMessageID]) throws -> Set<GmailLabelID> {
        try read { db in
            var labels = Set<GmailLabelID>()
            let tids = try Self.threadRowIDs(account: account.rawValue, messages: ids, in: db)
            for tid in tids {
                for stored in try String.fetchAll(db.cached("SELECT server_label_ids FROM messages WHERE tid = ?"),
                                                  arguments: [tid]) {
                    for label in stored.split(separator: ",") where !label.isEmpty { labels.insert(GmailLabelID(String(label))) }
                }
            }
            return labels
        }
    }

    /// The Gmail thread ids that hold these messages.
    public func gmailThreadIDs(account: AccountID, messages ids: [GmailMessageID]) throws -> [GmailThreadID] {
        try read { db in
            let tids = try Self.threadRowIDs(account: account.rawValue, messages: ids, in: db)
            return try tids.sorted().compactMap { tid in
                try String.fetchOne(db, sql: "SELECT gmail_thread_id FROM threads WHERE tid = ?", arguments: [tid])
                    .map { GmailThreadID($0) }
            }
        }
    }

    static func threadRowIDs(account: Int64, messages ids: [GmailMessageID], in db: Database) throws -> Set<Int64> {
        var tids = Set<Int64>()
        for id in ids {
            if let tid = try Int64.fetchOne(db.cached("SELECT tid FROM messages WHERE account_id = ? AND gmail_message_id = ?"),
                                            arguments: [account, id.rawValue]) { tids.insert(tid) }
        }
        return tids
    }

    /// Puts a reminder back after this device returned the thread in the same moment another device re-reminded it:
    /// the messages leave the Inbox again and lose the "Reminder" marker. Returns whether a change was queued.
    public func restoreReminderAfterRace(account: AccountID, messageIDs: [GmailMessageID]) throws -> Bool {
        try write { db in
            let a = account.rawValue
            var targets: [OpTarget] = []
            for id in messageIDs {
                if let r = try Row.fetchOne(db, sql: """
                    SELECT mid, tid, label_ids FROM messages WHERE account_id = ? AND gmail_message_id = ?
                    """, arguments: [a, id.rawValue]) {
                    targets.append(OpTarget(mid: r["mid"], tid: r["tid"], gmailID: id.rawValue, labels: Labels.split(r["label_ids"])))
                }
            }
            guard !targets.isEmpty else { return false }
            let index = try LabelIndex.load(account: a, in: db)
            var remove = ["INBOX"]
            if let returned = index.keyByName[OHGmailLabels.reminderReturned] { remove.append(returned) }
            let add = [index.keyByName[OHGmailLabels.reminder]].compactMap { $0 }
            _ = try OpWriter.modifyLabels(account: a, targets: targets, add: add, remove: remove, origin: .scheduler,
                                          coalesce: false, in: db)
            try LabelOverlay.recompute(mids: Set(targets.map(\.mid)), in: db)
            try ThreadAggregator.refresh(tids: Set(targets.map(\.tid)), in: db)
            return true
        }
    }

    /// One-time upgrade to the single reminders switch: it stays off only when both old switches were off.
    public func unifyReminderSchedulerSetting() throws {
        try write { db in
            let task = "settings.reminders.unified.v1"
            let done = try Bool.fetchOne(db, sql: "SELECT 1 FROM maintenance_tasks WHERE task = ? AND state = 'done'",
                                         arguments: [task]) ?? false
            guard !done else { return }
            func stored(_ key: String) throws -> Bool? {
                guard let json = try String.fetchOne(db, sql: "SELECT value_json FROM settings WHERE scope = 'global' AND key = ?",
                                                     arguments: [key]) else { return nil }
                return try? JSONDecoder().decode(Bool.self, from: Data(json.utf8))
            }
            let snooze = try stored(SettingKey<Bool>.schedulerSnoozeEnabled.name) ?? true
            let reminders = try stored(SettingKey<Bool>.schedulerRemindersEnabled.name) ?? true
            try Self.upsertSetting(scope: .global, key: SettingKey<Bool>.schedulerRemindersEnabled.name,
                                   json: (snooze || reminders) ? "true" : "false", in: db)
            try db.execute(sql: """
                INSERT INTO maintenance_tasks (task, state, cursor, updated_at) VALUES (?, 'done', NULL, ?)
                ON CONFLICT(task) DO UPDATE SET state = 'done', cursor = NULL, updated_at = excluded.updated_at
                """, arguments: [task, nowMillis()])
            // Why: `settings` is WITHOUT ROWID, so observers only wake on the pulse row
            try db.execute(sql: "UPDATE observation_pulse SET seq = seq + 1 WHERE id = 1")
        }
    }
}
