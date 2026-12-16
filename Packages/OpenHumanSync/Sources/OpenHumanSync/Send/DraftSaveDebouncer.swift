import Foundation
import OpenHumanCore
import OpenHumanStore

// Why: each upload sends the whole MIME message, attachments included, so uploads wait for a pause in typing.
// A long session still reaches Gmail once per `maxWait`; close, send and quit flush at once.
public actor DraftSaveDebouncer {
    public struct Cadence: Sendable, Equatable {
        public var quiet: Duration
        public var maxWait: Duration

        public init(quiet: Duration, maxWait: Duration) {
            self.quiet = quiet
            self.maxWait = max(maxWait, quiet)
        }
    }

    public static let interval: Duration = .seconds(5)
    public static let maxWait: Duration = .seconds(30)
    public static let largeCadence = Cadence(quiet: .seconds(15), maxWait: .seconds(120))
    public static let largeAttachmentBytes = 5 * 1024 * 1024

    private let store: MailStore
    private let clock: any OHClock
    private let cadence: Cadence
    private let largeCadence: Cadence
    private let largeAttachmentBytes: Int
    private let onEnqueued: @Sendable (DraftID, OperationID) -> Void
    private let log = Log(.queue)
    private var timers: [DraftID: (token: UInt64, since: Date, task: Task<Void, Never>)] = [:]
    private var nextToken: UInt64 = 0

    public init(store: MailStore, clock: any OHClock, interval: Duration = DraftSaveDebouncer.interval,
                maxWait: Duration = DraftSaveDebouncer.maxWait,
                largeCadence: Cadence = DraftSaveDebouncer.largeCadence,
                largeAttachmentBytes: Int = DraftSaveDebouncer.largeAttachmentBytes,
                onEnqueued: @escaping @Sendable (DraftID, OperationID) -> Void = { _, _ in }) {
        self.store = store
        self.clock = clock
        self.cadence = Cadence(quiet: interval, maxWait: maxWait)
        self.largeCadence = largeCadence
        self.largeAttachmentBytes = largeAttachmentBytes
        self.onEnqueued = onEnqueued
    }

    // Each edit moves the upload to `quiet` after it, but never past `maxWait` after the first unsaved edit
    public func noteEdit(_ id: DraftID) {
        let now = clock.now
        let previous = timers.removeValue(forKey: id)
        previous?.task.cancel()
        let since = previous?.since ?? now
        let chosen = pace(for: id)
        let deadline = min(now.addingTimeInterval(chosen.quiet.timeInterval),
                           since.addingTimeInterval(chosen.maxWait.timeInterval))
        nextToken += 1
        let token = nextToken, clock = self.clock
        timers[id] = (token, since, Task {
            do { try await clock.sleep(until: deadline) } catch { return }
            self.fire(id, token: token)
        })
    }

    @discardableResult
    public func flush(_ id: DraftID) -> OperationID? {
        timers.removeValue(forKey: id)?.task.cancel()
        return enqueue(id)
    }

    public func flushAll() {
        for id in timers.keys.sorted(by: { $0.rawValue < $1.rawValue }) { flush(id) }
    }

    public func cancel(_ id: DraftID) {
        timers.removeValue(forKey: id)?.task.cancel()
    }

    public var pending: Set<DraftID> { Set(timers.keys) }

    private func fire(_ id: DraftID, token: UInt64) {
        guard timers[id]?.token == token else { return }
        timers[id] = nil
        enqueue(id)
    }

    private func pace(for id: DraftID) -> Cadence {
        guard let attachments = (try? store.draft(id))?.content.attachments else { return cadence }
        let bytes = attachments.reduce(0) { $0 + max($1.size, 0) }
        return bytes >= largeAttachmentBytes ? largeCadence : cadence
    }

    @discardableResult
    private func enqueue(_ id: DraftID) -> OperationID? {
        do {
            // Why: a draft whose current version already reached Gmail (or that is gone) needs no second upload
            guard let draft = try store.draft(id), draft.isDirty else { return nil }
            let op = try store.saveDraftRemotely(id)
            onEnqueued(id, op)
            return op
        } catch {
            log.notice("draft \(id.rawValue): remote save skipped (\(String(describing: type(of: error))))")
            return nil
        }
    }
}
