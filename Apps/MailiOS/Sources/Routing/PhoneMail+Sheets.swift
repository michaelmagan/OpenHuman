import Foundation

extension PhoneMail {
    /// Shows `next` in the root slot. Replacing a different destination dismisses the old one first and presents
    /// the new one from `sheetDidDismiss()`, because SwiftUI drops a presentation requested during a dismissal.
    func present(_ next: PhoneSheet) {
        guard let current = sheet else {
            sheet = next
            return
        }
        if current.id == next.id {
            sheet = next
            return
        }
        queuedSheet = next
        nestedSheet = nil
        sheet = nil
    }

    func dismissSheet() {
        queuedSheet = nil
        nestedSheet = nil
        sheet = nil
    }

    /// Dismisses the root slot only when it shows `kind`.
    func dismiss(_ kind: PhoneSheet.Kind) {
        if sheet?.kind == kind { dismissSheet() }
    }

    func presentNested(_ next: PhoneSheet) {
        nestedSheet = next
    }

    func dismissNested() {
        nestedSheet = nil
    }

    /// Called by the sheet host when a presentation finished dismissing.
    func sheetDidDismiss() {
        guard sheet == nil else { return }
        if let work = dismissalWork {
            dismissalWork = nil
            work()
        }
        guard let queued = queuedSheet else { return }
        queuedSheet = nil
        sheet = queued
    }

    /// Runs `work` when the root presentation has finished dismissing, for a destination that must present from
    /// the shell (the composer) while a full-screen cover is still up.
    func afterDismissal(_ work: @escaping @MainActor () -> Void) {
        dismissalWork = work
    }

    func isShowing(_ kind: PhoneSheet.Kind) -> Bool { sheet?.kind == kind }

    var remindTarget: RemindTarget? {
        if case .remind(let target) = sheet { return target }
        return nil
    }

    func presentSettings(page: SettingsPage? = nil) { present(.settings(page)) }
    func presentCalendar() { present(.calendar) }
}
