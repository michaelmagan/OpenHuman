import Foundation
import GRDB
import OpenHumanCore
import Synchronization

final class ParticipantsMemo: Sendable {
    static let shared = ParticipantsMemo()
    static let limit = 8192

    // Canonically equivalent JSON strings can carry different bytes in a display name.
    private struct Key: Hashable, Sendable {
        let json: String

        static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.json.utf8.elementsEqual(rhs.json.utf8)
        }

        func hash(into hasher: inout Hasher) {
            var text = json
            text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    private let cache = Mutex<[Key: [ParticipantSummary]]>([:])

    var count: Int { cache.withLock { $0.count } }

    func removeAll() {
        cache.withLock { $0.removeAll(keepingCapacity: true) }
    }

    func people(_ json: String, decoder: JSONDecoder) -> [ParticipantSummary] {
        if json == "[]" { return [] }
        let key = Key(json: json)
        if let hit = cache.withLock({ $0[key] }) { return hit }
        let decoded = ((try? decoder.decode([WirePerson].self, from: Data(json.utf8))) ?? []).map {
            ParticipantSummary(name: $0.n, email: $0.e, isMe: $0.me != 0, hasUnread: $0.u != 0)
        }
        return cache.withLock { values in
            if let hit = values[key] { return hit }
            if values.count >= Self.limit { values.removeAll(keepingCapacity: true) }
            values[key] = decoded
            return decoded
        }
    }
}

private func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

extension MailStore: MailReading {
    public func accounts() throws -> [AccountItem] {
        try read { db in
            let decoder = JSONDecoder()
            return try Row.fetchAll(db.cached("SELECT * FROM accounts ORDER BY position, account_id"))
                .map { Self.accountItem($0, decoder: decoder) }
        }
    }

    public func account(matching emailOrAlias: String) throws -> AccountItem? {
        try read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM accounts WHERE email = ?1 OR alias = ?1",
                             arguments: [emailOrAlias]).map(Self.accountItem)
        }
    }

    public func labels(account: AccountID) throws -> [LabelItem] {
        try read { db in try Self.labelItems(account: account.rawValue, in: db) }
    }

    public func label(account: AccountID, key: String) throws -> LabelItem? {
        try read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM labels WHERE account_id = ? AND key = ?",
                             arguments: [account.rawValue, key]).map(Self.labelItem)
        }
    }

    public func splits(account: AccountID) throws -> [SplitItem] {
        try read { db in try Self.splitItems(account: account.rawValue, in: db) }
    }

    public func threadPage(view: MailboxView, after: ThreadCursor?, limit: Int) throws -> ThreadPage {
        try read { db in
            let (raw, boosts) = try Self.pageWithBoosts(view: view, after: after, limit: limit, in: db)
            return try ReminderReturns.decorate(Self.withCategories(raw, in: db), boosts: boosts, in: db)
        }
    }

    public func threadRefs(view: MailboxView, limit: Int) throws -> [ThreadRef] {
        try read { db in
            guard let resolved = try Self.resolve(view, in: db) else { return [] }
            let order = resolved.direction < 0 ? "DESC" : "ASC"
            let rows = try Row.fetchAll(db.cached("""
                SELECT t.tid, t.account_id, t.gmail_thread_id
                FROM thread_labels AS tl JOIN threads AS t ON t.tid = tl.tid
                WHERE tl.label_rid = ? \(Self.viewFilter(view))
                ORDER BY tl.sort_at \(order), tl.tid \(order)
                LIMIT ?
                """), arguments: [resolved.rid, max(limit, 0)])
            return rows.map { row in
                let tid: Int64 = row[0]
                return ThreadRef(accountID: AccountID(row[1] as Int64), rowID: ThreadRowID(rawValue: tid),
                                 gmailThreadID: GmailThreadID(row[2] as String))
            }
        }
    }

    public func thread(_ ref: ThreadRef) throws -> ThreadListItem? {
        try read { db in try Self.threadItem(tid: ref.rowID.rawValue, in: db) }
    }

    public func thread(account: AccountID, gmailThreadID: GmailThreadID) throws -> ThreadRef? {
        try read { db in
            try Row.fetchOne(db, sql: "SELECT tid FROM threads WHERE account_id = ? AND gmail_thread_id = ?",
                             arguments: [account.rawValue, gmailThreadID.rawValue]).map {
                ThreadRef(accountID: account, rowID: ThreadRowID(rawValue: $0["tid"]), gmailThreadID: gmailThreadID)
            }
        }
    }

    public func threadDetail(_ id: ThreadRowID) throws -> ThreadDetail? {
        let dir = attachmentsDirectory
        return try read { db in try Self.detail(id, attachmentsDirectory: dir, in: db) }
    }

    public func message(account: AccountID, gmailMessageID: GmailMessageID) throws -> MessageItem? {
        let dir = attachmentsDirectory
        return try read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM messages WHERE account_id = ? AND gmail_message_id = ?",
                                             arguments: [account.rawValue, gmailMessageID.rawValue]) else { return nil }
            let mid: Int64 = row["mid"]
            return Self.messageItem(row, attachments: try Self.attachmentItems(mids: [mid], directory: dir, in: db)[mid] ?? [])
        }
    }

    public func body(_ id: MessageRowID) throws -> MessageBody? {
        let dir = attachmentsDirectory
        return try read { db in try Self.bodyItem(id, attachmentsDirectory: dir, in: db) }
    }

    public func attachments(message: MessageRowID) throws -> [AttachmentItem] {
        let dir = attachmentsDirectory
        return try read { db in try Self.attachmentItems(mids: [message.rawValue], directory: dir, in: db)[message.rawValue] ?? [] }
    }

    public func counts(account: AccountID) throws -> MailboxCounts {
        try read { db in try Self.mailboxCounts(account: account, in: db) }
    }

    public func syncStatus(account: AccountID) throws -> SyncStatus {
        try read { db in try Self.syncStatus(account: account, lease: try Self.leaseInfo(account: account.rawValue, in: db), in: db) }
    }

    public func operations(account: AccountID?, statuses: Set<OperationStatus>, limit: Int) throws -> [OperationItem] {
        try read { db in try Self.operationItems(account: account, statuses: statuses, limit: limit, in: db) }
    }

    public func operation(_ id: OperationID) throws -> OperationItem? {
        try read { db in try Self.operationItem(id: id.rawValue, in: db) }
    }

    public func syncLog(account: AccountID, limit: Int) throws -> [SyncLogEntry] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM sync_log WHERE account_id = ? ORDER BY started_at DESC, log_id DESC LIMIT ?
                """, arguments: [account.rawValue, max(limit, 0)]).map { r in
                let finished: Int64? = r["finished_at"]
                return SyncLogEntry(accountID: account, startedAt: date(r["started_at"]), finishedAt: finished.map(date),
                                    kind: r["kind"], outcome: r["outcome"], quotaUnits: r["quota_units"],
                                    requests: r["requests"], added: r["added"], changed: r["changed"],
                                    deleted: r["deleted"], errorCode: r["error_code"], detail: r["detail"])
            }
        }
    }
}

extension MailStore {
    var attachmentsDirectory: URL { location.attachmentsDirectory }

    static func operationItems(account: AccountID?, statuses: Set<OperationStatus>, limit: Int, in db: Database) throws -> [OperationItem] {
        var clauses: [String] = []
        var args: [any DatabaseValueConvertible] = []
        if let account { clauses.append("account_id = ?"); args.append(account.rawValue) }
        if !statuses.isEmpty {
            clauses.append("status IN (\(Array(repeating: "?", count: statuses.count).joined(separator: ", ")))")
            args += statuses.map(\.rawValue).sorted()
        }
        args.append(max(limit, 0))
        let filter = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        return try Row.fetchAll(db, sql: "SELECT * FROM pending_operations \(filter) ORDER BY op_id LIMIT ?",
                                arguments: StatementArguments(args.map { $0.databaseValue })).map(operationItem)
    }

    static let mailboxLabelsAndSplitsSQL = """
        SELECT l.label_rid, l.key, l.total_threads, l.unread_threads, s.split_id
        FROM labels l
        LEFT JOIN splits s ON s.label_rid = l.label_rid AND s.account_id = l.account_id AND s.enabled = 1
        WHERE l.account_id = ?
        """

    static let mailboxDraftAndOpCountsSQL = """
        SELECT COALESCE(SUM(CASE WHEN state IN ('editing', 'failed') THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN review_state = 'pending' THEN 1 ELSE 0 END), 0),
               (SELECT count(*) FROM pending_operations WHERE account_id = ?1 AND status = 'failed')
        FROM drafts
        WHERE account_id = ?1 AND state IN ('editing', 'failed', 'scheduled')
        """

    static func mailboxCounts(account: AccountID, in db: Database) throws -> MailboxCounts {
        var byLabel: [LabelRowID: LabelCount] = [:]
        var inboxUnread = 0
        var splitUnread: [SplitID: Int] = [:]
        for r in try Row.fetchAll(db.cached(mailboxLabelsAndSplitsSQL), arguments: [account.rawValue]) {
            let unread: Int = r[3]
            byLabel[LabelRowID(rawValue: r[0])] = LabelCount(total: r[2], unread: unread)
            if (r[1] as String) == "INBOX" { inboxUnread = unread }
            if let splitID: String = r[4] { splitUnread[SplitID(splitID)] = unread }
        }
        let countsRow = try Row.fetchOne(db.cached(mailboxDraftAndOpCountsSQL), arguments: [account.rawValue])
        let drafts: Int = countsRow?[0] ?? 0
        let review: Int = countsRow?[1] ?? 0
        let failed: Int = countsRow?[2] ?? 0
        return MailboxCounts(accountID: account, byLabel: byLabel, inboxUnread: inboxUnread, splitUnread: splitUnread,
                             draftsCount: drafts, pendingReviewCount: review, failedOperationCount: failed)
    }

    static let syncStatusOpCountsSQL = """
        SELECT COALESCE(SUM(CASE WHEN status IN ('pending', 'in_flight') THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN status = 'failed' THEN 1 ELSE 0 END), 0)
        FROM pending_operations
        WHERE account_id = ? AND status IN ('pending', 'in_flight', 'failed')
        """

    static func syncStatus(account: AccountID, lease: LeaseInfo?, in db: Database) throws -> SyncStatus {
        guard let r = try Row.fetchOne(db.cached("SELECT * FROM sync_state WHERE account_id = ?"),
                                       arguments: [account.rawValue]) else {
            throw StoreError.notFound("sync_state \(account.rawValue)")
        }
        let history: Int64? = r["history_id"]
        let lastSuccess: Int64? = r["last_success_at"], lastAttempt: Int64? = r["last_attempt_at"]
        let oldest: Int64? = r["backfill_oldest_at"]
        let opsRow = try Row.fetchOne(db.cached(syncStatusOpCountsSQL), arguments: [account.rawValue])
        let pending: Int = opsRow?[0] ?? 0
        let failed: Int = opsRow?[1] ?? 0
        return SyncStatus(
            accountID: account, phase: SyncPhase(rawValue: r["phase"]) ?? .new,
            historyID: history.map { HistoryID(UInt64($0)) }, lastSuccessAt: lastSuccess.map(date),
            lastAttemptAt: lastAttempt.map(date), backfillOldest: oldest.map(date),
            backfillComplete: r["backfill_complete"], consecutiveFailures: r["consecutive_failures"],
            lastError: r["last_error_message"], owner: lease, pendingOperations: pending, failedOperations: failed,
            generation: r["generation"])
    }

    static func splitItems(account: Int64, in db: Database) throws -> [SplitItem] {
        let decoder = JSONDecoder()
        return try Row.fetchAll(db.cached("""
            SELECT s.*, l.unread_threads, l.total_threads FROM splits s JOIN labels l ON l.label_rid = s.label_rid
            WHERE s.account_id = ? ORDER BY s.position, s.created_at, s.split_id
            """), arguments: [account]).compactMap { r in
            guard let rule = try? decoder.decode(SplitRule.self, from: Data((r["rule_json"] as String).utf8)) else { return nil }
            let role: String? = r["role"]
            return SplitItem(id: SplitID(r["split_id"] as String), accountID: AccountID(r["account_id"]),
                             labelRowID: LabelRowID(rawValue: r["label_rid"]), name: r["name"], position: r["position"],
                             ruleText: r["rule_text"], rule: rule, enabled: r["enabled"],
                             unreadThreads: r["unread_threads"], totalThreads: r["total_threads"],
                             isImportanceSplit: role == "important")
        }
    }

    static func accountItem(_ r: Row) -> AccountItem {
        accountItem(r, decoder: JSONDecoder())
    }

    static func accountItem(_ r: Row, decoder: JSONDecoder) -> AccountItem {
        let sendAs = ((r["send_as_json"] as String).data(using: .utf8))
            .flatMap { try? decoder.decode([SendAsIdentity].self, from: $0) } ?? []
        return AccountItem(id: AccountID(r["account_id"]), email: r["email"], displayName: r["display_name"],
                           alias: r["alias"], color: r["color"], position: r["position"],
                           status: AccountStatus(rawValue: r["status"]) ?? .active, sendAs: sendAs,
                           grantedScopes: (r["granted_scopes"] as String).split(separator: " ").map(String.init))
    }

    static func labelItem(_ r: Row) -> LabelItem {
        LabelItem(id: LabelRowID(rawValue: r["label_rid"]), accountID: AccountID(r["account_id"]), key: r["key"],
                  kind: LabelKind(rawValue: r["kind"]) ?? .user, name: r["name"], displayName: r["display_name"],
                  colorBackground: r["color_bg"], colorText: r["color_text"], isHidden: r["is_hidden"],
                  position: r["position"], totalThreads: r["total_threads"], unreadThreads: r["unread_threads"])
    }

    static func labelItems(account: Int64, in db: Database) throws -> [LabelItem] {
        try Row.fetchAll(db.cached("""
            SELECT * FROM labels WHERE account_id = ?
            ORDER BY CASE kind WHEN 'system' THEN 0 WHEN 'category' THEN 1 WHEN 'user' THEN 2
                               WHEN 'virtual' THEN 3 ELSE 4 END,
                     CASE WHEN kind = 'user' THEN name END COLLATE NOCASE, position, label_rid
            """), arguments: [account]).map(labelItem)
    }

    static let systemKeys: [SystemMailbox: String] = [
        .inbox: "INBOX", .starred: "STARRED", .important: "IMPORTANT", .unread: "UNREAD", .sent: "SENT",
        .drafts: "DRAFT", .allMail: "oh:allmail", .trash: "TRASH", .spam: "SPAM", .snoozed: "oh:snoozed",
        .scheduled: "oh:scheduled", .reminders: "oh:reminders", .waiting: "oh:waiting",
        .done: "oh:allmail",
    ]

    static let doneFilter = "AND t.in_inbox = 0 AND t.message_count > 0"

    static func viewFilter(_ view: MailboxView) -> String {
        if case .system(_, .done) = view { return doneFilter }
        return ""
    }

    static func resolve(_ view: MailboxView, in db: Database) throws
        -> (account: Int64, rid: Int64, direction: Int, totalThreads: Int)? {
        let account: Int64
        let sql: String
        let arg: String
        switch view {
        case let .system(a, box):
            account = a.rawValue
            sql = "SELECT label_rid, sort_direction, total_threads FROM labels WHERE account_id = ? AND key = ?"
            arg = systemKeys[box]!
        case let .label(a, id):
            account = a.rawValue
            sql = "SELECT label_rid, sort_direction, total_threads FROM labels WHERE account_id = ? AND key = ?"
            arg = id.rawValue
        case let .split(a, id):
            account = a.rawValue
            sql = """
                SELECT l.label_rid, l.sort_direction, l.total_threads FROM splits s JOIN labels l ON l.label_rid = s.label_rid
                WHERE s.account_id = ? AND s.split_id = ?
                """
            arg = id.rawValue
        case let .splitOther(a):
            account = a.rawValue
            sql = "SELECT label_rid, sort_direction, total_threads FROM labels WHERE account_id = ? AND key = ?"
            arg = "oh:split:other"
        case .unified:
            throw StoreError.unsupportedView("unified")
        }
        guard let r = try Row.fetchOne(db.cached(sql), arguments: [account, arg]) else { return nil }
        return (account, r[0], r[1], r[2])
    }

    private static let hasPendingSQL = """
        EXISTS (SELECT 1 FROM pending_op_messages pom JOIN messages m ON m.mid = pom.mid
                JOIN pending_operations o ON o.op_id = pom.op_id
                WHERE m.tid = t.tid AND o.status IN ('pending', 'in_flight')) AS has_pending
        """

    private static func columns(hasPending: String) -> String {
        """
        t.tid, t.account_id, t.gmail_thread_id, t.subject, t.snippet, t.participants_display, t.participants_json,
        t.message_count, t.unread_count, t.draft_count, t.attachment_count, t.is_starred, t.is_important,
        t.user_label_rids, t.last_message_at, t.snoozed_until, t.reminder_at, t.scheduled_send_at,
        \(hasPending),
        t.importance, t.split_chip_rids, t.in_inbox, t.sort_boost_at
        """
    }

    static let listColumns = columns(hasPending: hasPendingSQL)
    static let pageColumns = columns(hasPending: "0 AS has_pending")
    static let listColumnCount = 23

    static func reminderBoost(from r: Row) -> ReminderReturns.Boost? {
        guard (r[21] as Bool), let boost: Int64 = r[22], (r[16] as Int64?) == nil else { return nil }
        return ReminderReturns.Boost(boost: boost, lastMessageAt: r[14])
    }

    static func pendingThreadIDs(in db: Database) throws -> Set<Int64> {
        Set(try Int64.fetchAll(db.cached("""
            SELECT m.tid FROM pending_operations o
            JOIN pending_op_messages pom ON pom.op_id = o.op_id
            JOIN messages m ON m.mid = pom.mid
            WHERE o.status IN ('pending', 'in_flight')
            """)))
    }

    static func listItem(_ r: Row, sortAt: Int64, unread: Bool, decoder: JSONDecoder,
                         pending: Set<Int64>? = nil) -> ThreadListItem {
        let tid: Int64 = r[0]
        let people = ParticipantsMemo.shared.people(r[6], decoder: decoder)
        let rids = (r[13] as String).split(separator: ",").compactMap { Int64($0) }
        let snoozed: Int64? = r[15], reminder: Int64? = r[16], scheduled: Int64? = r[17]
        return ThreadListItem(
            id: ThreadRowID(rawValue: tid),
            ref: ThreadRef(accountID: AccountID(r[1] as Int64), rowID: ThreadRowID(rawValue: tid),
                           gmailThreadID: GmailThreadID(r[2] as String)),
            subject: r[3], snippet: r[4], participantsDisplay: r[5],
            participants: people,
            messageCount: r[7], unreadCount: r[8], isUnread: unread,
            draftCount: r[9], attachmentCount: r[10], isStarred: r[11],
            isImportant: r[12], userLabelIDs: rids.map { LabelRowID(rawValue: $0) },
            lastMessageAt: date(r[14]), sortAt: date(sortAt), snoozedUntil: snoozed.map(date),
            reminderAt: reminder.map(date), scheduledSendAt: scheduled.map(date),
            hasPendingChanges: pending.map { $0.contains(tid) } ?? r[18], importance: ThreadImportance(rawValue: r[19]) ?? .normal,
            splitChipIDs: (r[20] as String).split(separator: ",").compactMap { Int64($0) }.map { LabelRowID(rawValue: $0) })
    }

    static let maxPageLimit = 500
    static let maxWindowLimit = 2000

    static func page(view: MailboxView, after: ThreadCursor?, limit: Int, maxLimit: Int = maxPageLimit,
                     in db: Database) throws -> ThreadPage {
        try pageWithBoosts(view: view, after: after, limit: limit, maxLimit: maxLimit, in: db).page
    }

    private static func pageWithBoosts(
        view: MailboxView, after: ThreadCursor?, limit: Int, maxLimit: Int = maxPageLimit,
        resolved given: (account: Int64, rid: Int64, direction: Int, totalThreads: Int)? = nil,
        in db: Database
    ) throws -> (page: ThreadPage, boosts: [Int64: ReminderReturns.Boost]) {
        let resolved: (account: Int64, rid: Int64, direction: Int, totalThreads: Int)
        if let given {
            resolved = given
        } else if let found = try resolve(view, in: db) {
            resolved = found
        } else {
            return (ThreadPage(items: []), [:])
        }
        let n = min(max(limit, 1), maxLimit)
        let newestFirst = resolved.direction < 0
        let cmp = newestFirst ? "<" : ">"
        let order = newestFirst ? "DESC" : "ASC"
        var args: [any DatabaseValueConvertible] = [resolved.rid]
        var cursorSQL = ""
        if let after {
            cursorSQL = "AND (tl.sort_at, tl.tid) \(cmp) (?, ?)"
            args += [after.sortAt, after.tid]
        }
        args.append(n + 1)
        let rows = try Row.fetchAll(db.cached("""
            SELECT \(pageColumns), tl.sort_at, tl.unread
            FROM thread_labels AS tl JOIN threads AS t ON t.tid = tl.tid
            WHERE tl.label_rid = ? \(viewFilter(view)) \(cursorSQL)
            ORDER BY tl.sort_at \(order), tl.tid \(order)
            LIMIT ?
            """), arguments: StatementArguments(args.map { $0.databaseValue }))
        let pending = try pendingThreadIDs(in: db)
        let decoder = JSONDecoder()
        let sortColumn = listColumnCount, unreadColumn = listColumnCount + 1
        var items: [ThreadListItem] = []
        items.reserveCapacity(min(rows.count, n))
        var boosts: [Int64: ReminderReturns.Boost] = [:]
        for row in rows.prefix(n) {
            let item = listItem(row, sortAt: row[sortColumn], unread: row[unreadColumn], decoder: decoder, pending: pending)
            items.append(item)
            if let boost = reminderBoost(from: row) { boosts[item.id.rawValue] = boost }
        }
        var next: ThreadCursor?
        if rows.count > n {
            let last = rows[n - 1]
            next = ThreadCursor(sortAt: last[sortColumn], tid: last[0])
        }
        return (ThreadPage(items: items, nextCursor: next), boosts)
    }

    static func window(view: MailboxView, limit: Int, in db: Database) throws -> ThreadWindow {
        guard let resolved = try resolve(view, in: db) else {
            return ThreadWindow(items: [], hasMore: false, totalCount: 0)
        }
        let (raw, boosts) = try pageWithBoosts(view: view, after: nil, limit: limit, maxLimit: maxWindowLimit,
                                               resolved: resolved, in: db)
        let decorated = try ReminderReturns.decorate(withCategories(raw, in: db), boosts: boosts, in: db)
        let extra = viewFilter(view)
        let total: Int
        if extra.isEmpty {
            total = resolved.totalThreads
        } else {
            total = try Int.fetchOne(db.cached("""
                SELECT COUNT(*) FROM thread_labels AS tl JOIN threads AS t ON t.tid = tl.tid
                WHERE tl.label_rid = ? \(extra)
                """), arguments: [resolved.rid]) ?? 0
        }
        return ThreadWindow(items: decorated.items, hasMore: decorated.nextCursor != nil, totalCount: total)
    }

    static func threadItem(tid: Int64, in db: Database) throws -> ThreadListItem? {
        guard let r = try Row.fetchOne(db.cached("SELECT \(listColumns) FROM threads t WHERE t.tid = ?"), arguments: [tid])
        else { return nil }
        let item = try withCategories(listItem(r, sortAt: r[14], unread: (r[8] as Int) > 0, decoder: JSONDecoder()), in: db)
        return try ReminderReturns.decorate(item, boost: reminderBoost(from: r), in: db)
    }

    static func threadItems(tids: [Int64], in db: Database) throws -> [Int64: ThreadListItem] {
        guard !tids.isEmpty else { return [:] }
        var seen = Set<Int64>()
        let unique = tids.filter { seen.insert($0).inserted }
        let pending = try pendingThreadIDs(in: db)
        let decoder = JSONDecoder()
        var items: [ThreadListItem] = []
        items.reserveCapacity(unique.count)
        var boosts: [Int64: ReminderReturns.Boost] = [:]
        for start in stride(from: 0, to: unique.count, by: 500) {
            let chunk = unique[start..<min(start + 500, unique.count)]
            let rows = try Row.fetchAll(db.cached("""
                SELECT \(pageColumns) FROM threads t WHERE t.tid IN (SELECT value FROM json_each(?))
                """), arguments: [SQLJSON.int64Array(chunk)])
            for row in rows {
                let item = listItem(row, sortAt: row[14], unread: (row[8] as Int) > 0, decoder: decoder, pending: pending)
                items.append(item)
                if let boost = reminderBoost(from: row) { boosts[item.id.rawValue] = boost }
            }
        }
        let decorated = try ReminderReturns.decorate(withCategories(items, in: db), boosts: boosts, in: db)
        return Dictionary(uniqueKeysWithValues: decorated.map { ($0.id.rawValue, $0) })
    }

    static func attachmentItems(mids: [Int64], directory: URL, in db: Database) throws -> [Int64: [AttachmentItem]] {
        guard !mids.isEmpty else { return [:] }
        var out: [Int64: [AttachmentItem]] = [:]
        for start in stride(from: 0, to: mids.count, by: 500) {
            let chunk = mids[start..<min(start + 500, mids.count)]
            let rows = try Row.fetchAll(db.cached("""
                SELECT * FROM attachments WHERE mid IN (SELECT value FROM json_each(?))
                """), arguments: [SQLJSON.int64Array(chunk)])
            for r in rows {
                let mid: Int64 = r["mid"]
                out[mid, default: []].append(attachmentItem(r, directory: directory))
            }
        }
        for mid in out.keys {
            out[mid]?.sort { $0.id < $1.id }
        }
        return out
    }

    static func localURL(_ relative: String?, directory: URL) -> URL? {
        guard let relative, !relative.isEmpty, !relative.hasPrefix("/") else { return nil }
        let base = directory.deletingLastPathComponent()
        let url = base.appendingPathComponent(relative).standardizedFileURL
        let allowed = directory.standardizedFileURL.path + "/"
        return url.path.hasPrefix(allowed) ? url : nil
    }

    static func attachmentItem(_ r: Row, directory: URL) -> AttachmentItem {
        AttachmentItem(id: r["aid"], messageRowID: MessageRowID(rawValue: r["mid"]), partID: r["part_id"],
                              filename: r["filename"], mimeType: r["mime_type"], size: r["size"],
                              contentID: r["content_id"], isInline: r["is_inline"],
                              localFileURL: localURL(r["local_path"], directory: directory),
                              gmailAttachmentID: r["gmail_attachment_id"])
    }

    static func messageItem(_ r: Row, attachments: [AttachmentItem], decoder: JSONDecoder? = nil) -> MessageItem {
        let jsonDecoder = decoder ?? JSONDecoder()
        func addrs(_ column: String) -> [EmailAddress] {
            WireAddress.decode(r[column], decoder: jsonDecoder).map { EmailAddress(name: $0.n, email: $0.e) }
        }
        let from: EmailAddress? = (r["from_email"] as String?).map { EmailAddress(name: r["from_name"], email: $0) }
        let headerDate: Int64? = r["header_date"]
        let refs = (r["references_ids"] as String?)?.split(separator: " ").map(String.init) ?? []
        return MessageItem(
            id: MessageRowID(rawValue: r["mid"]), gmailMessageID: GmailMessageID(r["gmail_message_id"]),
            date: date(r["internal_date"]), headerDate: headerDate.map(date), from: from, to: addrs("to_json"),
            cc: addrs("cc_json"), bcc: addrs("bcc_json"), replyTo: addrs("reply_to_json"), subject: r["subject"],
            snippet: HTMLEntities.decode(r["snippet"]),
            labelIDs: (r["label_ids"] as String).split(separator: ",").map { GmailLabelID(String($0)) },
            isUnread: r["is_unread"], isStarred: r["is_starred"], isDraft: r["is_draft"], isFromMe: r["is_from_me"],
            inTrash: r["in_trash"], inSpam: r["in_spam"], rfc822MessageID: r["rfc822_message_id"],
            inReplyTo: r["in_reply_to"], references: refs, listUnsubscribe: r["list_unsubscribe"],
            listUnsubscribePost: r["list_unsubscribe_post"], hasCalendarInvite: r["has_calendar_invite"],
            bodyState: BodyState(rawValue: r["body_state"]) ?? .none, attachments: attachments)
    }

    static func detail(_ id: ThreadRowID, attachmentsDirectory: URL, in db: Database) throws -> ThreadDetail? {
        guard var item = try threadItem(tid: id.rawValue, in: db) else { return nil }
        item.sortAt = item.lastMessageAt
        let rows = try Row.fetchAll(db.cached("SELECT * FROM messages WHERE tid = ? ORDER BY internal_date ASC, mid ASC"),
                                    arguments: [id.rawValue])
        let atts = try attachmentItems(mids: rows.map { $0["mid"] }, directory: attachmentsDirectory, in: db)
        let decoder = JSONDecoder()
        let messages = rows.map { messageItem($0, attachments: atts[$0["mid"] as Int64] ?? [], decoder: decoder) }
        var labels: [LabelItem] = []
        if !item.userLabelIDs.isEmpty {
            let ids = SQLJSON.int64Array(item.userLabelIDs.map(\.rawValue))
            let statement = try db.cached("SELECT * FROM labels WHERE label_rid IN (SELECT value FROM json_each(?))")
            let items = try Row.fetchAll(statement, arguments: [ids]).map(labelItem)
            let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            labels = item.userLabelIDs.compactMap { byID[$0] }
        }
        let drafts = try Row.fetchAll(db.cached("""
            SELECT * FROM drafts WHERE tid = ? AND state NOT IN ('sent', 'discarded') ORDER BY updated_at DESC, draft_uuid
            """), arguments: [id.rawValue]).map { draftItem($0, decoder: decoder) }
        return ThreadDetail(thread: item, messages: messages, labels: labels, drafts: drafts,
                            snooze: try snoozeInfo(tid: id.rawValue, in: db), reminder: try reminderInfo(tid: id.rawValue, in: db),
                            hiddenMessageIDs: try hiddenReminderMessages(rows: rows, account: item.ref.accountID.rawValue,
                                                                         in: db))
    }

    static func bodyItem(_ id: MessageRowID, attachmentsDirectory: URL, in db: Database) throws -> MessageBody? {
        guard let r = try Row.fetchOne(db.cached("SELECT * FROM message_bodies WHERE mid = ?"), arguments: [id.rawValue])
        else { return nil }
        var inline: [String: AttachmentItem] = [:]
        for a in try Row.fetchAll(db.cached("SELECT * FROM attachments WHERE mid = ? AND is_inline = 1 AND content_id IS NOT NULL"),
                                  arguments: [id.rawValue]) {
            let item = attachmentItem(a, directory: attachmentsDirectory)
            if let cid = item.contentID { inline[cid] = item }
        }
        let warnings = (r["decode_warnings"] as String?)?.split(separator: "\n").map(String.init) ?? []
        let format = (r["text_format"] as String?).flatMap(BodyTextFormat.init(rawValue:)) ?? .fixed
        return MessageBody(messageRowID: id, html: r["html"], text: r["text"], hasRemoteContent: r["has_remote_content"],
                           inlineParts: inline, decodeWarnings: warnings, textFormat: format)
    }
}
