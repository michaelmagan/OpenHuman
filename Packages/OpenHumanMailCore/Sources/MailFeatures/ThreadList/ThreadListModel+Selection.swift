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
        guard total > checkedCount, total <= checkEverythingCap, headerCheck == .all else { return nil }
        return total
    }

    /// True from the click on the offer until every conversation is loaded and checked, while the user leaves the
    /// checks alone and runs no action on the list. Actions wait for it, so none acts on part of the place.
    public var checkingEverything: Bool {
        guard let request = checkEverythingRequest else { return false }
        return request.revision == selection.revision
    }

    /// True while the checks are still those "Select all" set for the whole place.
    public var holdsEverything: Bool {
        everythingHold == selection.revision && !selection.checked.isEmpty
    }

    /// The most rows a check of the whole place loads before it gives up, for a place that keeps growing.
    nonisolated static let checkEverythingRowBound = checkEverythingLimit * 2

    /// Checks every conversation in the place at the click: its keys are read once from the data source, the list
    /// loads until it holds all of them, and only those are checked. Mail that joins the place later stays unchecked.
    public func checkEverything() {
        guard let count = checkEverythingOffer else { return }
        checkEverythingRuns += 1
        let run = checkEverythingRuns
        everythingHold = nil
        checkEverythingRequest = CheckEverythingRequest(run: run, count: count, revision: selection.revision)
        setRefreshesEverything(true)
        loadEverything()
        startCheckEverything(run: run)
    }

    func receivedPlaceKeys(_ keys: [ThreadKey]?, run: Int) {
        guard var request = checkEverythingRequest, request.run == run else { return }
        guard let keys else { return endCheckEverything(.failed) }
        guard keys.count <= checkEverythingCap else { return endCheckEverything(.tooMany) }
        request.keys = Set(keys)
        request.count = keys.count
        checkEverythingRequest = request
        settleCheckEverything()
    }

    func settleCheckEverything() {
        guard let request = checkEverythingRequest else { return keepEverythingLoaded() }
        guard request.revision == selection.revision else { return endCheckEverything(.stopped) }
        guard !isPagingUnavailable, !pagingFailed, rows.count <= Self.checkEverythingRowBound else {
            return endCheckEverything(.failed)
        }
        if hasUnloadedConversations { loadEverything() }
        guard let keys = request.keys else { return }
        guard !hasUnloadedConversations || keys.allSatisfy({ index(of: $0) != nil }) else { return }
        var checked = Set<ThreadKey>(minimumCapacity: keys.count)
        for row in rows where keys.contains(row.id) { checked.insert(row.id) }
        selection.replaceChecked(with: checked, anchor: rows.first { checked.contains($0.id) }?.id)
        everythingHold = selection.revision
        endCheckEverything(.finished)
    }

    private func keepEverythingLoaded() {
        guard everythingHold != nil else { return }
        guard holdsEverything, !pagingFailed, !isPagingUnavailable else {
            everythingHold = nil
            setRefreshesEverything(false)
            return
        }
        if hasUnloadedConversations { loadEverything() }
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
    let run: Int
    /// The number of conversations offered at the click, then the number the place held when its keys were read.
    public internal(set) var count: Int
    let revision: Int
    /// The conversations in the place when the check began; nil until they are read.
    var keys: Set<ThreadKey>?
}

/// How a "Select all" for the whole place ended, with the number checked after it.
public struct CheckEverythingOutcome: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case finished, stopped, failed, tooMany }

    public let kind: Kind
    public let checked: Int
    let run: Int

    /// A notice for an outcome the user did not ask for.
    public var notice: String? {
        let checked = "\(self.checked.formatted()) checked."
        switch kind {
        case .finished, .stopped: return nil
        case .failed: return "Couldn't load every conversation. \(checked)"
        case .tooMany:
            return "Select all covers up to \(ThreadListModel.checkEverythingLimit.formatted()). \(checked)"
        }
    }

    /// What VoiceOver hears when the check ends.
    public var spoken: String {
        switch kind {
        case .finished: "\(checked.formatted()) checked"
        case .stopped: "Select all stopped. \(checked.formatted()) checked"
        case .failed, .tooMany: notice ?? ""
        }
    }
}
