import Foundation
import MailModel
import Observation

@MainActor
@Observable
public final class SelectionModel {
    public private(set) var checked: Set<ThreadKey> = []
    public private(set) var anchor: ThreadKey?
    /// Set when every checked conversation left the list by a change the user did not make here (another device, a
    /// rule). The next action must not fall back to the cursor row instead.
    public private(set) var checksVanished = false
    /// Counts the user's changes to the checks; a prune after rows leave the list does not count.
    public private(set) var revision = 0
    public internal(set) var pendingCursor: ThreadKey?
    public var scrollTop: ThreadKey?
    public var scrollOffset: Double = 0

    public init() {}

    public func toggle(_ key: ThreadKey) {
        revision += 1
        checksVanished = false
        if checked.remove(key) == nil { checked.insert(key) }
        anchor = key
    }

    public func extend(to key: ThreadKey, from start: ThreadKey?, in rows: [ThreadKey]) {
        revision += 1
        checksVanished = false
        let origin = anchor ?? start ?? key
        guard let a = rows.firstIndex(of: origin), let b = rows.firstIndex(of: key) else {
            checked.insert(key)
            return
        }
        checked.formUnion(rows[min(a, b)...max(a, b)])
        anchor = origin
    }

    func extend(to key: ThreadKey, from start: ThreadKey?, in list: ThreadListModel) {
        revision += 1
        checksVanished = false
        let origin = anchor ?? start ?? key
        guard let a = list.index(of: origin), let b = list.index(of: key) else {
            checked.insert(key)
            return
        }
        let range = list.rows[min(a, b)...max(a, b)]
        checked.formUnion(range.lazy.map(\.id))
        anchor = origin
    }

    func restoreChecked(_ keys: [ThreadKey]) {
        revision += 1
        checksVanished = false
        checked = Set(keys)
        anchor = keys.last
    }

    public func clearChecked() {
        revision += 1
        checksVanished = false
        checked.removeAll()
        anchor = nil
        checkBeforeHintDismissed = false
    }

    public var checkBeforeHintDismissed = false

    public func checkAll(in rows: [ThreadKey]) {
        guard let first = rows.first, let last = rows.last else { return }
        clearChecked()
        extend(to: last, from: first, in: rows)
    }

    func checkAll(in list: ThreadListModel) {
        revision += 1
        let rows = list.rows
        guard let first = rows.first else { return }
        clearChecked()
        checked = Set(rows.lazy.map(\.id))
        anchor = first.id
    }

    func replaceChecked(with keys: Set<ThreadKey>, anchor: ThreadKey?) {
        revision += 1
        let dismissed = checkBeforeHintDismissed
        clearChecked()
        checkBeforeHintDismissed = dismissed
        checked = keys
        self.anchor = anchor
    }

    public func checkFromHere(cursor: ThreadKey?, in rows: [ThreadKey]) {
        guard let cursor, rows.contains(cursor), !offersCheckBefore(in: rows) else { return checkAll(in: rows) }
        let dismissed = checkBeforeHintDismissed
        clearChecked()
        checkBeforeHintDismissed = dismissed
        if let last = rows.last { extend(to: last, from: cursor, in: rows) }
    }

    func checkFromHere(cursor: ThreadKey?, in list: ThreadListModel) {
        revision += 1
        guard let cursor, let start = list.index(of: cursor), !offersCheckBefore(in: list) else {
            return checkAll(in: list)
        }
        let suffix = list.rows[start...]
        let dismissed = checkBeforeHintDismissed
        clearChecked()
        checkBeforeHintDismissed = dismissed
        checked = Set(suffix.lazy.map(\.id))
        anchor = cursor
    }

    public func offersCheckBefore(in rows: [ThreadKey]) -> Bool {
        guard let start = rows.firstIndex(where: checked.contains), start > 0,
              checked.count == rows.count - start else { return false }
        return rows[start...].allSatisfy(checked.contains)
    }

    func offersCheckBefore(in list: ThreadListModel) -> Bool {
        guard !checked.isEmpty else { return false }
        let rowCount = list.rows.count
        guard checked.count < rowCount else { return false }
        var first = rowCount
        for key in checked {
            guard let index = list.index(of: key) else { return false }
            first = min(first, index)
        }
        // All checked rows are at or after first, so a matching count fills the suffix.
        return first > 0 && rowCount - first == checked.count
    }

    public func headerCheck(in rows: [ThreadKey]) -> SelectionHeaderCheck {
        guard !checked.isEmpty else { return .hidden }
        return !rows.isEmpty && rows.allSatisfy(checked.contains) ? .all : .some
    }

    func headerCheck(in list: ThreadListModel) -> SelectionHeaderCheck {
        guard !checked.isEmpty else { return .hidden }
        let rows = list.rows
        guard !rows.isEmpty, checked.count >= rows.count else { return .some }
        return rows.allSatisfy { checked.contains($0.id) } ? .all : .some
    }

    public func prune(keeping present: Set<ThreadKey>, vanished: Bool = false) {
        let had = !checked.isEmpty
        checked.formIntersection(present)
        if let anchor, !present.contains(anchor) { self.anchor = nil }
        if vanished, had, checked.isEmpty { checksVanished = true }
    }

    public func acknowledgeVanishedChecks() {
        if checksVanished { checksVanished = false }
    }

    public func targets(cursor: ThreadKey?, order rows: [ThreadKey]) -> [ThreadKey] {
        guard !checked.isEmpty else { return cursor.map { [$0] } ?? [] }
        let ordered = rows.filter(checked.contains)
        let missing = checked.subtracting(ordered).sorted { $0.rowID < $1.rowID }
        return ordered + missing
    }

    func targets(cursor: @autoclosure () -> ThreadKey?, in list: ThreadListModel?) -> [ThreadKey] {
        guard !checked.isEmpty else { return cursor().map { [$0] } ?? [] }
        guard let list else { return checked.sorted { $0.rowID < $1.rowID } }

        let rows = list.rows
        var ordered: [ThreadKey] = []
        ordered.reserveCapacity(min(checked.count, rows.count))
        if checked.count <= rows.count / 8 {
            var indices: [Int] = []
            indices.reserveCapacity(checked.count)
            var missing: [ThreadKey] = []
            for key in checked {
                if let index = list.index(of: key) {
                    indices.append(index)
                } else {
                    missing.append(key)
                }
            }
            indices.sort()
            ordered.append(contentsOf: indices.lazy.map { rows[$0].id })
            ordered.append(contentsOf: missing.sorted { $0.rowID < $1.rowID })
        } else {
            for row in rows where checked.contains(row.id) {
                ordered.append(row.id)
            }
            if ordered.count != checked.count {
                ordered.append(contentsOf: checked.subtracting(ordered).sorted { $0.rowID < $1.rowID })
            }
        }
        return ordered
    }
}
