import Foundation
import MailFeatures
import OpenHumanLinks

/// Where a shared item becomes a draft
@MainActor
protocol ShareDraftOpening: AnyObject {
    /// The mailbox is up and accounts are loaded, so a composer can open
    var canOpenDraft: Bool { get }
    /// Opens a new draft with the prefill and the files. False when no composer opened.
    func openDraft(_ prefill: ComposePrefill, files: [URL]) -> Bool
}

extension PhoneMail: ShareDraftOpening {
    var canOpenDraft: Bool { router.accountsLoaded }

    func openDraft(_ prefill: ComposePrefill, files: [URL]) -> Bool {
        guard let session = compose.open(link: prefill, account: nil) else { return false }
        // Why: attaching copies each file into the draft, so the shared copy can be deleted right after
        if !files.isEmpty { session.attach(files) }
        return true
    }
}

/// Takes what the share extension left in the App Group, opens a draft from it and deletes it.
@MainActor
final class SharePickup {
    private let store: () -> SharePayloadStore?
    private(set) var queue: [String] = []

    init(store: @escaping () -> SharePayloadStore? = { SharePayloadStore.appGroup() }) {
        self.store = store
    }

    func enqueue(_ id: String) {
        let id = id.uppercased()
        if !queue.contains(id) { queue.append(id) }
    }

    /// Queues what the extension left that no link announced (a hand-off whose link did not open the app)
    func enqueueWaiting(now: Date = Date()) {
        for id in store()?.pendingIDs(now: now) ?? [] { enqueue(id) }
    }

    /// Opens a draft for each queued payload, oldest first. A payload that is gone is dropped. When no draft can open
    /// yet, everything stays queued. Returns how many drafts opened.
    @discardableResult
    func drain(into opener: (any ShareDraftOpening)?, now: Date = Date()) -> Int {
        guard let opener, opener.canOpenDraft, let store = store() else { return 0 }
        var opened = 0
        while let id = queue.first {
            guard let loaded = store.load(id, now: now) else {
                queue.removeFirst()
                continue
            }
            guard opener.openDraft(Self.prefill(for: loaded.payload), files: loaded.files) else { return opened }
            queue.removeFirst()
            store.delete(id)
            opened += 1
        }
        return opened
    }

    static func prefill(for payload: SharePayload) -> ComposePrefill {
        ComposePrefill(to: payload.to, subject: payload.subject, body: payload.body)
    }
}
