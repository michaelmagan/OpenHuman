import Foundation
import OpenHumanCore
import OpenHumanStore
import Synchronization

/// Tracks drafts this process just uploaded or deleted so the following history sync can satisfy the echo locally
/// instead of re-fetching the same draft via `messages.get`, `drafts.list`, and `drafts.get`.
final class DraftEchoCache: Sendable {
    struct Entry: Sendable {
        let gmailDraftID: GmailDraftID
        let gmailMessageID: GmailMessageID
        let remoteDraft: RemoteDraftUpsert
        let messageUpsert: MessageUpsert
        let appliedLabelAdd: Set<String>
        let appliedLabelRemove: Set<String>
        let hasAgentMarker: Bool
    }

    private struct State {
        var byDraftID: [String: Entry] = [:]
        var byMessageID: [String: Entry] = [:]
        var messageOrder: [String] = []
        var expectedDeletedMessageIDs: Set<String> = []
        var deletedOrder: [String] = []
    }

    static let maxEntries = 256
    static let maxDeletedIDs = 512

    private let state = Mutex(State())

    func recordUpload(_ entry: Entry, replacedMessageID: GmailMessageID?) {
        state.withLock { s in
            let mid = entry.gmailMessageID.rawValue
            if let replaced = replacedMessageID?.rawValue, replaced != mid {
                Self.addDeleted(replaced, to: &s)
            }
            if let previous = s.byDraftID[entry.gmailDraftID.rawValue],
               previous.gmailMessageID.rawValue != mid {
                Self.addDeleted(previous.gmailMessageID.rawValue, to: &s)
            }
            s.byDraftID[entry.gmailDraftID.rawValue] = entry
            if s.byMessageID[mid] == nil { s.messageOrder.append(mid) }
            s.byMessageID[mid] = entry
            s.expectedDeletedMessageIDs.remove(mid)
            while s.messageOrder.count > Self.maxEntries {
                let oldest = s.messageOrder.removeFirst()
                if let removed = s.byMessageID.removeValue(forKey: oldest),
                   s.byDraftID[removed.gmailDraftID.rawValue]?.gmailMessageID.rawValue == oldest {
                    s.byDraftID.removeValue(forKey: removed.gmailDraftID.rawValue)
                }
            }
        }
    }

    func recordDeleted(gmailDraftID: GmailDraftID?, gmailMessageIDs: [GmailMessageID]) {
        state.withLock { s in
            if let draftID = gmailDraftID?.rawValue,
               let previous = s.byDraftID.removeValue(forKey: draftID) {
                Self.addDeleted(previous.gmailMessageID.rawValue, to: &s)
            }
            for id in gmailMessageIDs {
                Self.addDeleted(id.rawValue, to: &s)
            }
        }
    }

    func entry(forMessageID id: String) -> Entry? {
        state.withLock { s in
            guard !s.expectedDeletedMessageIDs.contains(id) else { return nil }
            return s.byMessageID[id]
        }
    }

    func entry(forDraftID id: String, messageID: String) -> Entry? {
        state.withLock { s in
            guard let entry = s.byDraftID[id], entry.gmailMessageID.rawValue == messageID else { return nil }
            return entry
        }
    }

    func isExpectedDeleted(_ messageID: String) -> Bool {
        state.withLock { $0.expectedDeletedMessageIDs.contains(messageID) }
    }

    func isTrackedDraftMessage(_ messageID: String) -> Bool {
        state.withLock { $0.byMessageID[messageID] != nil }
    }

    func clear() {
        state.withLock { $0 = State() }
    }

    private static func addDeleted(_ id: String, to s: inout State) {
        guard !id.isEmpty else { return }
        if s.expectedDeletedMessageIDs.insert(id).inserted {
            s.deletedOrder.append(id)
            while s.deletedOrder.count > maxDeletedIDs {
                let oldest = s.deletedOrder.removeFirst()
                s.expectedDeletedMessageIDs.remove(oldest)
            }
        }
    }
}
