import Foundation
import GRDB

enum OperationTargets {
    static func linkedOperations(mids: [Int64], in db: Database) throws -> Set<Int64> {
        guard !mids.isEmpty else { return [] }
        var ops = Set<Int64>()
        for start in stride(from: 0, to: mids.count, by: 500) {
            let chunk = mids[start..<min(start + 500, mids.count)]
            ops.formUnion(try Int64.fetchAll(db.cached("""
                SELECT op_id FROM pending_op_messages WHERE mid IN (SELECT value FROM json_each(?))
                """), arguments: [SQLJSON.int64Array(chunk)]))
        }
        return ops
    }

    @discardableResult
    static func cancelOrphans(_ ops: Set<Int64>, in db: Database) throws -> Int {
        guard !ops.isEmpty else { return 0 }
        let now = nowMillis()
        var cancelled = 0
        for op in ops.sorted() {
            try db.cached("""
                UPDATE pending_operations
                SET status = 'cancelled', claimed_by = NULL, last_error_code = 'target_gone',
                    last_error_message = 'the messages it targets no longer exist', updated_at = ?
                WHERE op_id = ? AND status = 'pending' AND kind IN ('modify_labels', 'trash', 'untrash')
                  AND NOT EXISTS (SELECT 1 FROM pending_op_messages WHERE op_id = ?)
                """).execute(arguments: [now, op, op])
            cancelled += db.changesCount
        }
        return cancelled
    }
}
