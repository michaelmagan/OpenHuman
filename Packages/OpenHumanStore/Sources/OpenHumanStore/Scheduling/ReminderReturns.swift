import Foundation
import GRDB
import OpenHumanCore

enum ReminderReturns {
    static let key = "reminders.returned"

    struct Boost {
        let boost: Int64
        let lastMessageAt: Int64
    }

    private struct Boosted {
        let tid: Int64
        let thread: String
        let boost: Int64
        let lastMessageAt: Int64
    }

    static func load(account: Int64, in db: Database) throws -> [String: Int64] {
        guard let json = try String.fetchOne(db.cached("SELECT value_json FROM settings WHERE scope = ? AND key = ?"),
                                             arguments: [MailStore.scopeString(.account(AccountID(account))), key])
        else { return [:] }
        return (try? JSONDecoder().decode([String: Int64].self, from: Data(json.utf8))) ?? [:]
    }

    static func record(account: Int64, gmailThreadID: String, at time: Int64, in db: Database) throws {
        var entries = try load(account: account, in: db)
        entries[gmailThreadID] = time
        let threadIDs = Array(entries.keys)
        var activeBoosts: [String: Int64] = [:]
        for start in stride(from: 0, to: threadIDs.count, by: 500) {
            let chunk = Array(threadIDs[start..<min(start + 500, threadIDs.count)])
            for row in try Row.fetchAll(db.cached("""
                SELECT gmail_thread_id, sort_boost_at FROM threads
                WHERE account_id = ? AND in_inbox = 1 AND sort_boost_at IS NOT NULL
                  AND gmail_thread_id IN (SELECT value FROM json_each(?))
                """), arguments: [account, SQLJSON.stringArray(chunk)]) {
                activeBoosts[row[0] as String] = row[1] as Int64
            }
        }
        var kept: [String: Int64] = [:]
        for (thread, at) in entries where activeBoosts[thread] == at {
            kept[thread] = at
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(kept), as: UTF8.self)
        try MailStore.upsertSetting(scope: .account(AccountID(account)), key: key, json: json, in: db)
    }

    static func decorate(_ items: [ThreadListItem], in db: Database) throws -> [ThreadListItem] {
        guard !items.isEmpty else { return items }
        let tids = items.map(\.id.rawValue)
        var boosts: [Int64: Boost] = [:]
        for chunk in chunks(tids) {
            for row in try Row.fetchAll(db.cached("""
                SELECT tid, sort_boost_at, last_message_at FROM threads
                WHERE tid IN (SELECT value FROM json_each(?)) AND in_inbox = 1 AND sort_boost_at IS NOT NULL AND reminder_at IS NULL
                """), arguments: [SQLJSON.int64Array(chunk)]) {
                boosts[row[0] as Int64] = Boost(boost: row[1] as Int64, lastMessageAt: row[2] as Int64)
            }
        }
        return try decorate(items, boosts: boosts, in: db)
    }

    static func decorate(_ items: [ThreadListItem], boosts: [Int64: Boost], in db: Database) throws -> [ThreadListItem] {
        guard !items.isEmpty else { return items }
        let labelled = try returnedByLabel(items, in: db)
        guard !boosts.isEmpty else { return mark(items, labelled) }
        var byAccount: [Int64: [Boosted]] = [:]
        for item in items {
            guard let found = boosts[item.id.rawValue] else { continue }
            byAccount[item.ref.accountID.rawValue, default: []].append(
                Boosted(tid: item.id.rawValue, thread: item.ref.gmailThreadID.rawValue, boost: found.boost,
                        lastMessageAt: found.lastMessageAt))
        }
        guard !byAccount.isEmpty else { return mark(items, labelled) }
        var returned = labelled
        for account in byAccount.keys.sorted() {
            let recorded = try load(account: account, in: db)
            var unmatched: [Boosted] = []
            for candidate in byAccount[account] ?? [] {
                if recorded[candidate.thread] == candidate.boost {
                    returned.insert(candidate.tid)
                } else {
                    unmatched.append(candidate)
                }
            }
            returned.formUnion(try superhumanReturns(account: account, candidates: unmatched, in: db))
        }
        return mark(items, returned)
    }

    private static func mark(_ items: [ThreadListItem], _ returned: Set<Int64>) -> [ThreadListItem] {
        guard !returned.isEmpty else { return items }
        return items.map { item in
            guard returned.contains(item.id.rawValue) else { return item }
            var copy = item
            copy.returnedByReminder = true
            return copy
        }
    }

    /// Threads in the Inbox whose newest message carries the label a fired reminder sets. The same rule on every
    /// device: any later message, a reply or the user's own, hides the marker.
    static func returnedByLabel(_ items: [ThreadListItem], in db: Database) throws -> Set<Int64> {
        var keys: [Int64: String] = [:]
        for account in Set(items.map(\.ref.accountID.rawValue)) {
            if let key = try ThreadActions.returnedKey(account: account, in: db) { keys[account] = key }
        }
        guard !keys.isEmpty else { return [] }
        let tids = items.filter { keys[$0.ref.accountID.rawValue] != nil }.map(\.id.rawValue)
        var result = Set<Int64>()
        for chunk in chunks(tids) {
            for row in try Row.fetchAll(db.cached("""
                SELECT m.tid, m.account_id, m.label_ids FROM messages m JOIN threads t ON t.tid = m.tid
                WHERE m.tid IN (SELECT value FROM json_each(?)) AND t.in_inbox = 1
                  AND m.is_draft = 0 AND m.in_trash = 0 AND m.in_spam = 0
                  AND NOT EXISTS (SELECT 1 FROM messages n WHERE n.tid = m.tid AND n.is_draft = 0 AND n.in_trash = 0
                                  AND n.in_spam = 0 AND (n.internal_date > m.internal_date
                                  OR (n.internal_date = m.internal_date AND n.mid > m.mid)))
                """), arguments: [SQLJSON.int64Array(chunk)]) {
                let account: Int64 = row["account_id"]
                guard let key = keys[account], Labels.split(row["label_ids"]).contains(key) else { continue }
                result.insert(row["tid"])
            }
        }
        return result
    }

    static func decorate(_ page: ThreadPage, in db: Database) throws -> ThreadPage {
        ThreadPage(items: try decorate(page.items, in: db), nextCursor: page.nextCursor)
    }

    static func decorate(_ page: ThreadPage, boosts: [Int64: Boost], in db: Database) throws -> ThreadPage {
        ThreadPage(items: try decorate(page.items, boosts: boosts, in: db), nextCursor: page.nextCursor)
    }

    static func decorate(_ item: ThreadListItem, in db: Database) throws -> ThreadListItem {
        try decorate([item], in: db)[0]
    }

    static func decorate(_ item: ThreadListItem, boost: Boost?, in db: Database) throws -> ThreadListItem {
        let boosts = boost.map { [item.id.rawValue: $0] } ?? [:]
        return try decorate([item], boosts: boosts, in: db)[0]
    }

    private static func superhumanReturns(account: Int64, candidates: [Boosted], in db: Database) throws -> Set<Int64> {
        guard !candidates.isEmpty else { return [] }
        let rule = try SuperhumanReminderRule.load(account: account, in: db)
        guard rule.isActive else { return [] }
        let sendersJSON = SQLJSON.stringArray(rule.senders.sorted())
        var fromSender = Set<Int64>()
        for chunk in chunks(candidates.map(\.tid)) {
            fromSender.formUnion(try Int64.fetchAll(db.cached("""
                SELECT DISTINCT tid FROM messages
                WHERE tid IN (SELECT value FROM json_each(?)) AND lower(trim(from_email)) IN (SELECT value FROM json_each(?))
                """), arguments: [SQLJSON.int64Array(chunk), sendersJSON]))
        }
        let matched = candidates.filter { fromSender.contains($0.tid) || rule.returned[$0.thread] != nil }
        guard !matched.isEmpty else { return [] }
        let messagesByThread = try ThreadAggregator.loadMessagesByThread(tids: matched.map(\.tid), in: db)
        var result = Set<Int64>()
        for candidate in matched {
            let messages = (messagesByThread[candidate.tid] ?? []).map { SuperhumanReminderRule.Candidate($0) }
            guard let back = rule.returnAt(messages, hidden: rule.hiddenMids(messages), gmailThreadID: candidate.thread),
                  back > candidate.lastMessageAt, back == candidate.boost else { continue }
            result.insert(candidate.tid)
        }
        return result
    }

    private static func chunks(_ ids: [Int64]) -> [[Int64]] {
        stride(from: 0, to: ids.count, by: 500).map { Array(ids[$0..<min($0 + 500, ids.count)]) }
    }
}
