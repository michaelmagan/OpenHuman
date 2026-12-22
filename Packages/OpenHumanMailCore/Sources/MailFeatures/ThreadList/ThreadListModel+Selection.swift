import Foundation
import MailModel

extension ThreadListModel {
    public var checkedCount: Int { selection.checked.count }

    public func isChecked(_ key: ThreadKey) -> Bool { selection.checked.contains(key) }

    public var actionTargets: [ThreadKey] {
        selection.targets(cursor: cursor, in: self)
    }

    @discardableResult
    public func toggleCheck(_ key: ThreadKey? = nil) -> Bool {
        guard let key = key ?? cursor, index(of: key) != nil else { return false }
        selection.toggle(key)
        return true
    }

    @discardableResult
    public func extendCheck(by delta: Int) -> Bool {
        guard let start = cursor else { return false }
        if selection.anchor == nil { selection.extend(to: start, from: start, in: [start]) }
        guard moveCursor(by: delta), let end = cursor else { return false }
        selection.extend(to: end, from: start, in: self)
        return true
    }

    public func checkAll() {
        selection.checkAll(in: self)
    }

    public func checkFromHere() {
        selection.checkFromHere(cursor: cursor, in: self)
    }

    public var headerCheck: SelectionHeaderCheck { selection.headerCheck(in: self) }

    /// The most conversations "Select all" for a whole place loads and checks; past it only the loaded rows are offered.
    public nonisolated static let checkEverythingLimit = 10_000

    /// True while the place holds conversations the list has not loaded, which a check of the rows cannot reach.
    public var hasUnloadedConversations: Bool { hasMore || placeholderCount > 0 }

    /// Every conversation in the place, loaded or not.
    public var conversationTotal: Int { max(totalCount, rows.count + placeholderCount) }

    /// The number to offer for "Select all" across the whole place: only once every loaded row is checked, more are
    /// left to load, and the list can load all of them.
    public var checkEverythingOffer: Int? {
        guard checkedCount > 0, !checkingEverything, hasUnloadedConversations, !isPagingUnavailable, !pagingFailed
        else { return nil }
        let total = conversationTotal
        guard total > checkedCount, total <= Self.checkEverythingLimit, headerCheck == .all else { return nil }
        return total
    }

    /// True from the click on the offer until every conversation is loaded and checked, while the user leaves the
    /// checks alone and runs no action on the list.
    public var checkingEverything: Bool {
        guard let request = checkEverythingRequest else { return false }
        return request.revision == selection.revision
    }

    /// Loads every conversation in the place, then checks them. Mail that reaches the top of the list after the click
    /// is left unchecked, so an action covers what was offered and the count shows.
    public func checkEverything() {
        guard let count = checkEverythingOffer else { return }
        let first = rows.first
        checkEverythingRequest = CheckEverythingRequest(count: count, checked: selection.checked,
                                                        revision: selection.revision,
                                                        boundary: first.map { ($0.sortAt, $0.id.rowID) })
        loadEverything()
        settleCheckEverything()
    }

    func settleCheckEverything() {
        guard let request = checkEverythingRequest else { return }
        guard request.revision == selection.revision, !isPagingUnavailable, !pagingFailed else {
            checkEverythingRequest = nil
            return
        }
        guard !hasUnloadedConversations else { return }
        checkEverythingRequest = nil
        let ordered = searchStatus?.ordering == .relevance
        var keys = Set<ThreadKey>(minimumCapacity: rows.count)
        let ascending = location.sortsAscending
        for row in rows where request.checked.contains(row.id) || ordered || !request.arrivedAfter(row, ascending: ascending) {
            keys.insert(row.id)
        }
        selection.replaceChecked(with: keys, anchor: rows.first { keys.contains($0.id) }?.id)
    }

    public var offersCheckBefore: Bool {
        !selection.checkBeforeHintDismissed && selection.offersCheckBefore(in: self)
    }

    public func headerCheckClicked() {
        if headerCheck == .all { clearChecks() } else { checkAll() }
    }

    @discardableResult
    public func clearChecks() -> Bool {
        guard !selection.checked.isEmpty || selection.anchor != nil else { return false }
        selection.clearChecked()
        return true
    }

    public func click(_ key: ThreadKey, extending: Bool = false, toggling: Bool = false) {
        guard index(of: key) != nil else { return }
        if toggling {
            selection.toggle(key)
        } else if extending {
            selection.extend(to: key, from: cursor ?? key, in: self)
        } else if !selection.checked.isEmpty || selection.anchor != nil {
            selection.clearChecked()
        }
        setCursor(key)
    }
}

public struct CheckEverythingRequest: Sendable {
    /// The number of conversations offered at the click.
    public let count: Int
    let checked: Set<ThreadKey>
    let revision: Int
    let boundary: (sortAt: Date, rowID: Int64)?

    /// A conversation that was not on the list at the click and sorts above its first row came in after the click.
    func arrivedAfter(_ row: ThreadRow, ascending: Bool) -> Bool {
        guard let boundary else { return false }
        let key = (row.sortAt, row.id.rowID), first = (boundary.sortAt, boundary.rowID)
        return ascending ? key < first : key > first
    }
}
