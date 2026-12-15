import Foundation
import GRDB
import OpenHumanCore

extension MailStore {
    static func withCategories(_ items: [ThreadListItem], in db: Database) throws -> [ThreadListItem] {
        guard !items.isEmpty else { return items }
        let accounts = Array(Set(items.map(\.ref.accountID.rawValue))).sorted()
        let categories: [Int64]
        if accounts.count == 1 {
            categories = try Int64.fetchAll(db.cached("""
                SELECT label_rid FROM labels WHERE account_id = ? AND kind = 'category'
                """), arguments: [accounts[0]])
        } else {
            categories = try Int64.fetchAll(db.cached("""
                SELECT label_rid FROM labels WHERE account_id IN (SELECT value FROM json_each(?)) AND kind = 'category'
                """), arguments: [SQLJSON.int64Array(accounts)])
        }
        guard !categories.isEmpty else { return items }
        let categoryJSON = SQLJSON.int64Array(categories)
        var byThread: [Int64: [LabelRowID]] = [:]
        let tids = items.map(\.id.rawValue)
        for start in stride(from: 0, to: tids.count, by: 500) {
            let chunk = tids[start..<min(start + 500, tids.count)]
            let rows = try Row.fetchAll(db.cached("""
                SELECT tid, label_rid FROM thread_labels
                WHERE tid IN (SELECT value FROM json_each(?)) AND label_rid IN (SELECT value FROM json_each(?))
                """), arguments: [SQLJSON.int64Array(chunk), categoryJSON])
            for row in rows {
                byThread[row[0] as Int64, default: []].append(LabelRowID(rawValue: row[1]))
            }
        }
        guard !byThread.isEmpty else { return items }
        return items.map { item in
            guard let rids = byThread[item.id.rawValue] else { return item }
            var copy = item
            copy.categoryLabelIDs = Array(Set(rids)).sorted { $0.rawValue < $1.rawValue }
            return copy
        }
    }

    static func withCategories(_ page: ThreadPage, in db: Database) throws -> ThreadPage {
        ThreadPage(items: try withCategories(page.items, in: db), nextCursor: page.nextCursor)
    }

    static func withCategories(_ item: ThreadListItem, in db: Database) throws -> ThreadListItem {
        try withCategories([item], in: db)[0]
    }
}
