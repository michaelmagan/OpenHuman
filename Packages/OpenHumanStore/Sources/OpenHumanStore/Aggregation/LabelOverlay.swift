import Foundation
import GRDB

enum LabelOverlay {
    static func recompute(mids: Set<Int64>, in db: Database) throws {
        guard !mids.isEmpty else { return }
        let sortedMids = mids.sorted()
        var resolvers: [Int64: NameResolver] = [:]
        let anyLive = try Bool.fetchOne(db.cached("SELECT EXISTS (SELECT 1 FROM pending_op_messages)")) ?? true
        let decoder = JSONDecoder()

        if sortedMids.count == 1, let mid = sortedMids.first {
            guard let row = try Row.fetchOne(db.cached("""
                SELECT account_id, server_label_ids, label_ids, is_unread, is_starred, is_draft, is_sent, in_trash, in_spam
                FROM messages WHERE mid = ?
                """), arguments: [mid]) else { return }
            let ops = !anyLive ? [] : try Row.fetchAll(db.cached("""
                SELECT o.kind, o.payload_json FROM pending_op_messages pom
                JOIN pending_operations o ON o.op_id = pom.op_id
                WHERE pom.mid = ? AND o.status IN ('pending', 'in_flight', 'succeeded')
                ORDER BY o.op_id
                """), arguments: [mid])
            try recomputeRow(mid: mid, row: row, ops: ops, resolvers: &resolvers, decoder: decoder, in: db)
            return
        }

        for start in stride(from: 0, to: sortedMids.count, by: 500) {
            let chunk = sortedMids[start..<min(start + 500, sortedMids.count)]
            let midsJSON = SQLJSON.int64Array(chunk)
            let rows = try Row.fetchAll(db.cached("""
                SELECT mid, account_id, server_label_ids, label_ids, is_unread, is_starred, is_draft, is_sent, in_trash, in_spam
                FROM messages WHERE mid IN (SELECT value FROM json_each(?)) ORDER BY mid
                """), arguments: [midsJSON])
            guard !rows.isEmpty else { continue }
            var opsByMid: [Int64: [Row]] = [:]
            if anyLive {
                for op in try Row.fetchAll(db.cached("""
                    SELECT pom.mid, o.kind, o.payload_json FROM pending_op_messages pom
                    JOIN pending_operations o ON o.op_id = pom.op_id
                    WHERE pom.mid IN (SELECT value FROM json_each(?)) AND o.status IN ('pending', 'in_flight', 'succeeded')
                    ORDER BY pom.mid, o.op_id
                    """), arguments: [midsJSON]) {
                    opsByMid[op["mid"], default: []].append(op)
                }
            }
            for row in rows {
                let mid: Int64 = row["mid"]
                try recomputeRow(mid: mid, row: row, ops: opsByMid[mid] ?? [], resolvers: &resolvers, decoder: decoder, in: db)
            }
        }
    }

    private static func recomputeRow(mid: Int64, row: Row, ops: [Row], resolvers: inout [Int64: NameResolver],
                                     decoder: JSONDecoder, in db: Database) throws {
        let account: Int64 = row["account_id"]
        var set = Labels.split(row["server_label_ids"])
        if !ops.isEmpty {
            let resolver = resolvers[account] ?? NameResolver(account: account)
            for op in ops {
                guard let kind = OperationKind(rawValue: op["kind"]) else { continue }
                try apply(OperationPayloadCodec.decode(kind: kind, json: op["payload_json"], decoder: decoder), to: &set) {
                    try resolver.key(for: $0, in: db)
                }
            }
            resolvers[account] = resolver
        }
        let joined = Labels.join(set)
        let unread = set.contains("UNREAD"), starred = set.contains("STARRED"), draft = set.contains("DRAFT")
        let sent = set.contains("SENT"), trash = set.contains("TRASH"), spam = set.contains("SPAM")
        if joined == (row["label_ids"] as String)
            && unread == (row["is_unread"] as Bool) && starred == (row["is_starred"] as Bool)
            && draft == (row["is_draft"] as Bool) && sent == (row["is_sent"] as Bool)
            && trash == (row["in_trash"] as Bool) && spam == (row["in_spam"] as Bool) { return }
        try db.cached("""
            UPDATE messages SET label_ids = ?, is_unread = ?, is_starred = ?, is_draft = ?, is_sent = ?,
                                in_trash = ?, in_spam = ?
            WHERE mid = ?
            """).execute(arguments: [joined, unread, starred, draft, sent, trash, spam, mid])
    }

    static func apply(_ payload: OperationPayload, to set: inout Set<String>,
                      resolveName: (String) throws -> String?) rethrows {
        switch payload {
        case let .modifyLabels(_, add, remove, addNames):
            set.formUnion(add.map(\.rawValue))
            for name in addNames { if let key = try resolveName(name) { set.insert(key) } }
            set.subtract(remove.map(\.rawValue))
        case .trash:
            set.insert("TRASH")
            set.subtract(["INBOX", "SPAM"])
        case .untrash:
            set.remove("TRASH")
        case .upsertDraft, .deleteDraft, .sendDraft, .createLabel, .renameLabel, .deleteLabel:
            break
        }
    }

    static func fold(_ payload: OperationPayload, into server: String) -> String {
        var set = Labels.split(server)
        apply(payload, to: &set) { _ in nil }
        return Labels.join(set)
    }

    static func fold(_ payload: OperationPayload, into server: String, account: Int64,
                     resolver: NameResolver? = nil, in db: Database) throws -> String {
        var set = Labels.split(server)
        let activeResolver = resolver ?? NameResolver(account: account)
        try apply(payload, to: &set) { try activeResolver.key(for: $0, in: db) }
        return Labels.join(set)
    }

    static func pendingNames(mids: [Int64], account: Int64, knownNames: [String: String],
                             decoder: JSONDecoder? = nil, in db: Database) throws -> [Int64: [String]] {
        guard !mids.isEmpty else { return [:] }
        let decoder = decoder ?? JSONDecoder()
        var out: [Int64: [String]] = [:]
        for start in stride(from: 0, to: mids.count, by: 500) {
            let chunk = mids[start..<min(start + 500, mids.count)]
            for row in try Row.fetchAll(db.cached("""
                SELECT pom.mid, o.payload_json FROM pending_op_messages pom
                JOIN pending_operations o ON o.op_id = pom.op_id
                WHERE pom.mid IN (SELECT value FROM json_each(?)) AND o.status IN ('pending', 'in_flight')
                  AND o.kind = 'modify_labels' AND instr(o.payload_json, '"addNames"') > 0
                ORDER BY o.op_id
                """), arguments: [SQLJSON.int64Array(chunk)]) {
                guard case let .modifyLabels(_, _, _, names) = try OperationPayloadCodec.decode(
                    kind: .modifyLabels, json: row["payload_json"], decoder: decoder) else { continue }
                let pending = names.filter { knownNames[$0] == nil }
                if !pending.isEmpty { out[row["mid"], default: []].append(contentsOf: pending) }
            }
        }
        return out
    }

    static func labelRowsCreated(account: Int64, names: Set<String>, in db: Database) throws -> Set<Int64> {
        guard !names.isEmpty else { return [] }
        let decoder = JSONDecoder()
        var mids = Set<Int64>(), tids = Set<Int64>()
        for row in try Row.fetchAll(db.cached("""
            SELECT op_id, payload_json FROM pending_operations
            WHERE account_id = ? AND status IN ('pending', 'in_flight') AND kind = 'modify_labels'
              AND instr(payload_json, '"addNames"') > 0
            """), arguments: [account]) {
            guard case let .modifyLabels(_, _, _, added) = try OperationPayloadCodec.decode(
                kind: .modifyLabels, json: row["payload_json"], decoder: decoder), !names.isDisjoint(with: added) else { continue }
            for r in try Row.fetchAll(db.cached("""
                SELECT m.mid, m.tid FROM pending_op_messages pom JOIN messages m ON m.mid = pom.mid WHERE pom.op_id = ?
                """), arguments: [row["op_id"] as Int64]) {
                mids.insert(r["mid"]); tids.insert(r["tid"])
            }
        }
        try recompute(mids: mids, in: db)
        return tids
    }

    final class NameResolver {
        let account: Int64
        private var cache: [String: String?] = [:]
        init(account: Int64) { self.account = account }

        func key(for name: String, in db: Database) throws -> String? {
            if let hit = cache[name] { return hit }
            let key = try String.fetchOne(db.cached("""
                SELECT key FROM labels WHERE account_id = ? AND name = ? AND kind IN ('system', 'category', 'user')
                """), arguments: [account, name])
            cache[name] = key
            return key
        }
    }
}
