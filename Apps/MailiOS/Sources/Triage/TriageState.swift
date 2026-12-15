import Foundation
import MailActions
import MailFeatures
import MailModel
import Observation

/// Phone-only list state that has no home in `AppEnvironment`: select mode, the unified inbox's checks and the thread
/// the last triage action ran on. Registered once in `PhoneServices`.
@MainActor @Observable
final class TriageState {
    var isSelecting = false
    /// Checked rows of All Inboxes, which has no `ThreadListModel` selection of its own
    var unifiedChecked: Set<ThreadKey> = []
    /// The conversation the last row action ran on; a confirmation sheet opened by that action belongs to it
    var lastThread: ThreadKey?
    /// Rows whose scheduled send is being rescheduled; the time picker the action asks for is shown for them
    var reschedulingThreads: [ThreadKey] = []
    @ObservationIgnored var presenter: PhoneActionPresenter?

    func beginSelecting() {
        isSelecting = true
    }

    func endSelecting() {
        isSelecting = false
        unifiedChecked = []
    }
}

extension PhoneMail {
    var triage: TriageState {
        if let existing = services.resolve(TriageState.self) { return existing }
        let state = TriageState()
        services.register(state)
        return state
    }

    /// Rows of the list on screen, in display order: the account's list, or All Inboxes.
    var shownRows: [ThreadRow] {
        if let unified = router.unifiedInbox { return unified.rows.map(\.thread) }
        return list?.rows ?? []
    }

    var isUnified: Bool { router.unifiedInbox != nil }

    var checkedKeys: [ThreadKey] {
        let checked: Set<ThreadKey> = isUnified ? triage.unifiedChecked : (list?.selection.checked ?? [])
        return shownRows.map(\.id).filter(checked.contains)
    }

    func isChecked(_ key: ThreadKey) -> Bool {
        isUnified ? triage.unifiedChecked.contains(key) : (list?.isChecked(key) ?? false)
    }

    func toggleCheck(_ key: ThreadKey) {
        if isUnified {
            if triage.unifiedChecked.remove(key) == nil { triage.unifiedChecked.insert(key) }
        } else {
            list?.toggleCheck(key)
        }
    }

    func checkAll() {
        if isUnified {
            triage.unifiedChecked = Set(shownRows.map(\.id))
        } else {
            list?.checkAll()
        }
    }

    func clearChecks() {
        if isUnified {
            triage.unifiedChecked = []
        } else {
            list?.clearChecks()
        }
    }

    func beginSelecting(with key: ThreadKey? = nil) {
        triage.beginSelecting()
        if let key, !isChecked(key) { toggleCheck(key) }
    }

    func endSelecting() {
        clearChecks()
        triage.endSelecting()
    }

    /// The rows a row action applies to: every checked row when the row is one of them, otherwise the row alone.
    func targets(for key: ThreadKey) -> [ThreadKey] {
        let checked = checkedKeys
        return triage.isSelecting && checked.contains(key) ? checked : [key]
    }
}
