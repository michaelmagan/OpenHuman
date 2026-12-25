import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

public actor OperationDrainer {
    public enum State: Sendable, Equatable { case idle, running, pausedNeedsReauth, stopped }

    public struct PassReport: Sendable, Equatable {
        public var claimed = 0
        public var succeeded = 0
        public var retried = 0
        public var failed = 0
        public var released = 0
        public var cancelled = 0
        public var gmailCalls = 0
        public init() {}
    }

    public static let claimLimit = 50
    public static let maxIDsPerCall = 1000
    public static let maxAttempts = 10
    public static let offlineRetry: Duration = .seconds(30)
    public static let defaultRateLimitRetry: Duration = .seconds(60)
    public static let maxSendAttempts = 5
    public static let unconfirmedRetry: Duration = .seconds(30)
    // How long a send Gmail confirmed retries recording its sent copy before it ends with the smallest record
    public static let sentRecordRetry: Duration = .seconds(86_400)
    public static let staleScheduleAge: Duration = .seconds(120)
    public static let offlineRecheck: Duration = .seconds(900)
    public static let noProgressFloor: Duration = .seconds(1)
    public static let noProgressCap: Duration = .seconds(60)

    public let account: AccountID
    private let store: MailStore
    private let api: any GmailAPI
    private let clock: any OHClock
    private let storeClock: any OHClock
    private let ownerID: String
    private let emit: @Sendable (EngineEvent) -> Void
    private let onApplied: @Sendable (Date) -> Void
    private let context: DrainContext
    private let gate: BackfillGate?
    private let draftEchoes: DraftEchoCache?
    // How many message ids go into one batchModify call; tests use a small value to cross chunk boundaries cheaply
    nonisolated let idsPerCall: Int
    private let log = Log(.queue)

    private var loopTask: Task<Void, Never>?
    private var sleeper: Task<Void, Error>?
    private var poked = false
    private var loops = false
    public private(set) var state: State = .idle
    public private(set) var passes = 0
    private(set) var offlineSkips = 0
    private var idleStreak = 0

    public init(account: AccountID, store: MailStore, api: any GmailAPI, clock: any OHClock,
                storeClock: any OHClock = SystemClock(), ownerID: String? = nil,
                emit: @escaping @Sendable (EngineEvent) -> Void = { _ in },
                onApplied: @escaping @Sendable (_ appliedAt: Date) -> Void = { _ in }, gate: BackfillGate? = nil) {
        self.gate = gate
        self.draftEchoes = nil
        self.idsPerCall = Self.maxIDsPerCall
        self.account = account
        self.store = store
        self.api = api
        self.clock = clock
        self.storeClock = storeClock
        self.ownerID = ownerID ?? store.writerID
        self.emit = emit
        self.onApplied = onApplied
        context = DrainContext(account: account, store: store, api: api, clock: clock)
    }

    init(account: AccountID, store: MailStore, api: any GmailAPI, clock: any OHClock,
         storeClock: any OHClock = SystemClock(), ownerID: String? = nil,
         emit: @escaping @Sendable (EngineEvent) -> Void = { _ in },
         onApplied: @escaping @Sendable (_ appliedAt: Date) -> Void = { _ in }, gate: BackfillGate? = nil,
         draftEchoes: DraftEchoCache?, idsPerCall: Int = OperationDrainer.maxIDsPerCall) {
        self.gate = gate
        self.draftEchoes = draftEchoes
        self.idsPerCall = max(1, idsPerCall)
        self.account = account
        self.store = store
        self.api = api
        self.clock = clock
        self.storeClock = storeClock
        self.ownerID = ownerID ?? store.writerID
        self.emit = emit
        self.onApplied = onApplied
        context = DrainContext(account: account, store: store, api: api, clock: clock)
    }

    public func start() {
        guard loopTask == nil else { return }
        loops = true
        state = .running
        loopTask = Task { await self.loop() }
    }

    public func stop() {
        loops = false
        loopTask?.cancel()
        sleeper?.cancel()
        loopTask = nil
        state = .stopped
    }

    // Ends the pause a refused write began. The caller knows the account's sign-in works again.
    @discardableResult
    public func resumeAfterReauth() -> Bool {
        guard state == .pausedNeedsReauth else { return false }
        guard loops else {
            state = .idle
            return true
        }
        state = .running
        if loopTask == nil {
            loopTask = Task { await self.loop() }
        } else {
            poke()
        }
        return true
    }

    public func poke() {
        poked = true
        sleeper?.cancel()
    }

    private func loop() async {
        while !Task.isCancelled {
            poked = false
            // Why: offline every claim fails after in-request retries; the network-up poke resumes draining
            if gate?.isOffline == true {
                offlineSkips += 1
                idleStreak = 0
                await nap(until: nil, idle: Self.offlineRecheck)
                continue
            }
            let passStarted = clock.now
            let report = await drainOnce()
            if Task.isCancelled || state == .pausedNeedsReauth { break }
            if poked { continue }
            var wake = (try? store.nextWakeTime(account: account)) ?? nil
            // Why: a failed claim or release can leave work due now with nothing done, and the loop must not spin on it.
            // Work that came due after the pass started was not missed by its claim, so it runs now, not after a delay
            if let due = wake, due <= passStarted, !Self.progressed(report) {
                idleStreak += 1
                wake = clock.now.addingTimeInterval(Self.noProgressDelay(streak: idleStreak).timeInterval)
            } else {
                idleStreak = 0
            }
            await nap(until: wake, idle: .seconds(86_400))
        }
        loopTask = nil
        if state == .running { state = .idle }
    }

    // Without a wake time, waits on real time, not the injected clock, so a virtual clock cannot spin
    private func nap(until wake: Date?, idle: Duration) async {
        let clock = self.clock
        let task = Task {
            if let wake { try await clock.sleep(until: wake) } else { try await Task.sleep(for: idle) }
        }
        sleeper = task
        _ = try? await task.value
        sleeper = nil
    }

    static func progressed(_ report: PassReport) -> Bool {
        report.succeeded + report.failed + report.retried + report.cancelled > 0
    }

    static func noProgressDelay(streak: Int) -> Duration {
        let doublings = min(max(streak - 1, 0), 16)
        return min(noProgressFloor * (1 << doublings), noProgressCap)
    }

    @discardableResult
    public func drainOnce(limit: Int? = nil, deadline: Date? = nil,
                          shouldStop: (@Sendable () -> Bool)? = nil) async -> PassReport {
        gate?.beginDraining()
        defer { gate?.endDraining() }
        return await drainPass(limit: limit, deadline: deadline, shouldStop: shouldStop)
    }

    private func drainPass(limit: Int?, deadline: Date?, shouldStop: (@Sendable () -> Bool)?) async -> PassReport {
        var report = PassReport()
        passes += 1
        func pastDeadline() -> Bool { (deadline.map { clock.now >= $0 } ?? false) || shouldStop?() == true }
        pass: while !Task.isCancelled, state != .pausedNeedsReauth, !pastDeadline() {
            let room = limit.map { $0 - report.claimed } ?? Self.claimLimit
            if room <= 0 { break }
            let ops: [OperationItem]
            do {
                ops = try store.claimReadyOperations(account: account, now: clock.now, limit: min(room, Self.claimLimit),
                                                     ownerID: ownerID)
            } catch {
                log.error("claim failed for account \(account.rawValue): \(AccountSyncer.code(error))")
                break
            }
            if ops.isEmpty { break }
            report.claimed += ops.count
            let groups = Self.groups(ops)
            for (index, group) in groups.enumerated() {
                if index > 0, pastDeadline() {
                    for op in groups[index...].flatMap({ $0 }) { release(op, at: clock.now, report: &report) }
                    break pass
                }
                let next = await execute(group, report: &report, pastDeadline: pastDeadline)
                if next != .proceed {
                    let rest = groups[(index + 1)...].flatMap { $0 }
                    for op in rest { release(op, at: clock.now, report: &report) }
                    // Why: bulk label work stopped between chunks for a send; claiming again puts the send first
                    if next == .reclaim { continue pass }
                    break pass
                }
            }
        }
        return report
    }

    static func groups(_ ops: [OperationItem]) -> [[OperationItem]] {
        var result: [[OperationItem]] = []
        for op in ops {
            if op.kind == .modifyLabels, let key = op.coalesceKey, var last = result.last,
               last.last?.kind == .modifyLabels, last.last?.coalesceKey == key {
                last.append(op)
                result[result.count - 1] = last
            } else {
                result.append([op])
            }
        }
        return result
    }

    func isStale(_ op: OperationItem) -> Bool {
        guard op.origin == .scheduler,
              storeClock.now.timeIntervalSince(op.createdAt) > Self.staleScheduleAge.timeInterval else { return false }
        switch op.payload {
        case .sendDraft:
            return op.attempts == 0
        case let .modifyLabels(_, add, remove, names):
            return !(add.map(\.rawValue) == ["INBOX"] && remove.isEmpty && names.isEmpty) && !isMuteRuleOp(add, remove, names)
                && !(names.isEmpty && BlockIngest.isBlockOp(add: add, remove: remove))
                && !isReminderBookkeeping(op) && !removesOnlyReturned(remove, add: add, names: names)
        // Why: a fire waits on the "Returned" marker; cancelling the marker as stale failed the return that depends on
        // it, so a reminder fired offline never put the thread back in Gmail's Inbox
        case let .createLabel(name):
            return name != OHGmailLabels.reminderReturned
        default:
            return true
        }
    }

    enum ReminderOp: Equatable {
        /// Removes reminder stamps (or markers); `returns` when it also adds INBOX (a fire, or a cancel by a reply).
        case stamps(Set<String>, returns: Bool)
        /// Takes automated messages back out of the Inbox while a reminder holds the thread.
        case rehide
    }

    /// A scheduler change that only makes sense while a certain reminder is still on the thread.
    func reminderOp(_ op: OperationItem) -> ReminderOp? {
        guard op.origin == .scheduler, case let .modifyLabels(_, add, remove, names) = op.payload else { return nil }
        let added = add.map(\.rawValue), removed = remove.map(\.rawValue)
        if names.isEmpty, added.isEmpty, removed == ["INBOX"] { return .rehide }
        let stamps = Set(removed.filter { isReminderStamp($0) })
        guard !stamps.isEmpty || removed.contains(where: { isReminderMarker($0) }) else { return nil }
        // Why: only a change made of reminder labels is the reminder's; one that also moves a user label is not
        guard names.allSatisfy({ $0 == OHGmailLabels.reminderReturned }), removed.allSatisfy({ stamps.contains($0) || isReminderMarker($0) }),
              added.allSatisfy({ $0 == "INBOX" || $0 == "UNREAD" || labelName($0) == OHGmailLabels.reminderReturned })
        else { return nil }
        return .stamps(stamps, returns: added.contains("INBOX"))
    }

    // Why: a fire (or a clear) already shows the thread where it belongs through the overlay; cancelling it as stale
    // after a rate limit or a reauth pause made a returned thread drop out again. Layers 1 and 2 still stop it once
    // another device changed the reminder.
    private func isReminderBookkeeping(_ op: OperationItem) -> Bool {
        if case .stamps? = reminderOp(op) { return true }
        return false
    }

    private func labelName(_ key: String) -> String? {
        ((try? store.label(account: account, key: key)) ?? nil)?.name
    }

    private func isReminderStamp(_ key: String, learned: [String: String] = [:]) -> Bool {
        guard let name = labelName(key) ?? learned[key], case let .schedule(label) = ScheduleLabel.parse(name) else {
            return false
        }
        return label.isReminder
    }

    /// Names of labels on the thread that this device has not synced yet (a stamp another device just created).
    /// nil when a name could not be fetched: the caller then cannot tell a new stamp from an ordinary label.
    private func learnNames(_ keys: Set<String>, report: inout PassReport) async -> [String: String]? {
        var names: [String: String] = [:]
        for key in keys.sorted() where labelName(key) == nil && !Self.isSystemLabel(key) {
            report.gmailCalls += 1
            do {
                names[key] = try await api.getLabel(id: key).name
            } catch GmailError.notFound {
                continue
            } catch {
                return nil
            }
        }
        return names
    }

    private func isReminderMarker(_ key: String) -> Bool {
        guard let name = labelName(key) else { return false }
        switch ScheduleLabel.parse(name) {
        case .marker(.reminder), .marker(.snoozed), .malformed(.reminder), .malformed(.snoozed): return true
        default: return false
        }
    }

    private func removesOnlyReturned(_ remove: [GmailLabelID], add: [GmailLabelID], names: [String]) -> Bool {
        guard add.isEmpty, names.isEmpty, remove.count == 1 else { return false }
        return labelName(remove[0].rawValue) == OHGmailLabels.reminderReturned
    }

    // Why: a reminder change decided on one device must not undo what another device did since. It may go out only
    // while a stamp it removes is still on the thread, and, when it returns the thread to the Inbox, while no other
    // stamp is there (another device re-reminded it). The marker never counts: it outlives every stamp.
    // `unknownIsStamp` treats a label whose name could not be learned as another device's new stamp.
    func reminderOpAllowed(_ kind: ReminderOp, threadLabels: Set<String>, learned: [String: String] = [:],
                           unknownIsStamp: Bool) -> Bool {
        var present = Set<String>()
        for key in threadLabels {
            let unknown = labelName(key) == nil && learned[key] == nil && !Self.isSystemLabel(key)
            if isReminderStamp(key, learned: learned) || (unknownIsStamp && unknown) { present.insert(key) }
        }
        switch kind {
        case .rehide:
            return !present.isEmpty
        case let .stamps(stamps, returns):
            guard !present.isDisjoint(with: stamps) else { return false }
            return !returns || present.isSubset(of: stamps)
        }
    }

    static func isSystemLabel(_ key: String) -> Bool {
        key == key.uppercased() && !key.contains("/") && !key.hasPrefix("Label_")
    }

    /// Layer 1: decided from the labels Gmail last showed for the whole thread; works offline.
    func reminderSuperseded(_ op: OperationItem) -> Bool {
        guard let kind = reminderOp(op), case let .modifyLabels(ids, _, _, _) = op.payload else { return false }
        guard let labels = try? store.threadServerLabelIDs(account: account, messages: ids) else { return false }
        return !reminderOpAllowed(kind, threadLabels: Set(labels.map(\.rawValue)), unknownIsStamp: false)
    }

    /// Layer 2: just before a reminder returns a thread, re-read Gmail's live labels.
    private func reminderLiveCheck(_ op: OperationItem, report: inout PassReport) async -> Bool {
        guard let kind = reminderOp(op), case .stamps(_, true) = kind,
              case let .modifyLabels(ids, _, _, _) = op.payload,
              let threads = try? store.gmailThreadIDs(account: account, messages: ids), !threads.isEmpty else { return true }
        var labels = Set<String>()
        for thread in threads {
            do {
                report.gmailCalls += 1
                let live = try await api.getThread(id: thread.rawValue, format: .minimal, metadataHeaders: [], priority: .queue)
                for message in live.messages ?? [] { labels.formUnion(message.labelIds ?? []) }
            } catch GmailError.notFound {
                return false
            } catch {
                return true
            }
        }
        // Why: a failed lookup (a rate limit) must not cancel a due return; layer 1 already allowed it
        guard let learned = await learnNames(labels, report: &report) else { return true }
        return reminderOpAllowed(kind, threadLabels: labels, learned: learned, unknownIsStamp: true)
    }

    /// Layer 3: another device may re-remind in the moment between the live check and the change. If a stamp the
    /// change did not remove is now on the thread, put that reminder back: take the thread out of the Inbox again.
    private func repairReminderRace(_ op: OperationItem, report: inout PassReport) async {
        guard case .stamps(let removed, true)? = reminderOp(op), case let .modifyLabels(ids, _, _, _) = op.payload,
              let threads = try? store.gmailThreadIDs(account: account, messages: ids) else { return }
        var labels = Set<String>()
        for thread in threads {
            guard let live = try? await api.getThread(id: thread.rawValue, format: .minimal, metadataHeaders: [],
                                                      priority: .queue) else { return }
            report.gmailCalls += 1
            for message in live.messages ?? [] { labels.formUnion(message.labelIds ?? []) }
        }
        guard let learned = await learnNames(labels, report: &report) else { return }
        let newer = labels.filter { isReminderStamp($0, learned: learned) && !removed.contains($0) }
        guard !newer.isEmpty else { return }
        do {
            if try store.restoreReminderAfterRace(account: account, messageIDs: ids) {
                log.notice("account \(account.rawValue): remind.race-repaired")
            }
        } catch {
            log.error("account \(account.rawValue): reminder race repair failed (\(AccountSyncer.code(error)))")
        }
    }

    private func isMuteRuleOp(_ add: [GmailLabelID], _ remove: [GmailLabelID], _ names: [String]) -> Bool {
        guard add.count == 1, remove.map(\.rawValue) == ["INBOX"], names.isEmpty,
              let label = (try? store.label(account: account, key: add[0].rawValue)) ?? nil else { return false }
        return label.name == OHGmailLabels.muted
    }

    // Why: an agent draft in Gmail Drafts can be undone; a send or a mail change from the CLI or an agent cannot
    func externalRefusal(_ op: OperationItem) -> Decision? {
        guard op.origin == .cli || op.origin == .agent, !isAgentDraftChange(op) else { return nil }
        return Decision(.fail(code: "not_applied_outside_app", message: "queued outside the app: not sent to Gmail"))
    }

    private func isAgentDraftChange(_ op: OperationItem) -> Bool {
        let id: DraftID
        switch op.payload {
        case let .upsertDraft(draft, _), let .deleteDraft(draft, _): id = draft
        case .sendDraft, .modifyLabels, .trash, .untrash, .createLabel, .renameLabel, .deleteLabel: return false
        }
        guard let draft = (try? store.draft(id)) ?? nil else { return false }
        return draft.origin != .user
    }

    enum Next { case proceed, stop, reclaim }

    private func execute(_ group: [OperationItem], report: inout PassReport, pastDeadline: () -> Bool) async -> Next {
        var live: [OperationItem] = []
        for op in group {
            if reminderSuperseded(op) {
                apply(Decision(.cancel(code: "superseded", message: "reminder changed elsewhere")), to: [op], report: &report)
            } else if isStale(op) {
                apply(Decision(.cancel(code: "stale_schedule", message: "scheduled action re-evaluated: queued too long")),
                      to: [op], report: &report)
            } else if let refusal = externalRefusal(op) {
                apply(refusal, to: [op], report: &report)
            } else {
                live.append(op)
            }
        }
        guard let first = live.first else { return .proceed }
        if live.count == 1, reminderOp(first) != nil, !(await reminderLiveCheck(first, report: &report)) {
            apply(Decision(.cancel(code: "superseded", message: "reminder changed elsewhere")), to: live, report: &report)
            return .proceed
        }
        let decision: Decision
        switch first.payload {
        case let .modifyLabels(_, add, remove, addNames):
            decision = await modifyLabels(live, add: add.map(\.rawValue), remove: remove.map(\.rawValue), addNames: addNames,
                                          report: &report, pastDeadline: pastDeadline)
        // Why: batchModify with TRASH trashes (Gmail drops INBOX itself) and without it untrashes, like messages.trash
        // and messages.untrash, but for 1000 messages per call instead of one
        case .trash:
            decision = await modifyLabels(live, add: ["TRASH"], remove: [], addNames: [], report: &report,
                                          pastDeadline: pastDeadline)
        case .untrash:
            decision = await modifyLabels(live, add: [], remove: ["TRASH"], addNames: [], report: &report,
                                          pastDeadline: pastDeadline)
        case let .createLabel(name):
            decision = await createLabel(name, report: &report)
        case let .renameLabel(labelID, name):
            decision = await renameLabel(labelID, to: name, report: &report)
        case let .deleteLabel(labelID):
            decision = await deleteLabel(labelID, report: &report)
        case let .upsertDraft(draft, _):
            decision = await DraftUpload(context: context).run(first, draftID: draft, report: &report)
        case let .deleteDraft(draft, gmailDraftID):
            decision = await deleteDraft(draft, gmailDraftID: gmailDraftID, report: &report)
        case let .sendDraft(draft):
            decision = await SendPipeline(context: context).run(first, draftID: draft, report: &report)
        }
        apply(decision, to: live, report: &report)
        if live.count == 1, case .complete = decision.disposition { await repairReminderRace(first, report: &report) }
        if decision.reclaim { return .reclaim }
        return decision.stopPass ? .stop : .proceed
    }

    // Runs in chunks of 1000 messages. Each finished chunk is recorded, so a retry continues where this one stopped,
    // and between chunks the work hands the queue to a send that became ready, or stops at the pass deadline. Messages
    // Gmail refuses on their own are set apart; the rest still runs.
    private func modifyLabels(_ group: [OperationItem], add: [String], remove: [String], addNames: [String],
                              report: inout PassReport, pastDeadline: () -> Bool) async -> Decision {
        var ids: [String] = []
        var seen = Set<String>()
        for op in group {
            for id in MailStore.targetIDs(of: op.payload) ?? [] where seen.insert(id.rawValue).inserted { ids.append(id.rawValue) }
        }
        var refused: [String] = []
        var refusal: GmailError?
        do {
            let named = try await context.labels.ensure(addNames, report: &report)
            for start in stride(from: 0, to: ids.count, by: idsPerCall) {
                let end = min(start + idsPerCall, ids.count)
                let chunk = Array(ids[start..<end])
                var applied = Set<String>()
                let rejected: [String]
                do {
                    rejected = try await modifyChunk(chunk, add: add + named, remove: remove, refusal: &refusal,
                                                     applied: &applied, report: &report)
                } catch let error as GmailError where Self.refusesWholeOp(error) {
                    // A refusal of every message (an unknown label, a missing scope): what is left fails with it. The
                    // messages Gmail already changed in this chunk are recorded first, so they do not fail with it
                    recordProgress(group, done: chunk.filter { applied.contains($0) })
                    refused += ids[start...].filter { !applied.contains($0) }
                    refusal = error
                    break
                } catch {
                    // Why: a retry must not count the messages this chunk already changed as still to do
                    recordProgress(group, done: chunk.filter { applied.contains($0) })
                    throw error
                }
                refused += rejected
                guard end < ids.count else { break }
                let rejectedSet = Set(rejected)
                recordProgress(group, done: chunk.filter { !rejectedSet.contains($0) })
                if (try? store.hasReadyPriorityOperation(account: account, now: clock.now)) == true {
                    return Decision(.release(at: clock.now), reclaim: true)
                }
                // Why: the progress is recorded, so stopping here for a background pass's deadline loses nothing
                if pastDeadline() { return Decision(.release(at: clock.now), stopPass: true) }
            }
        } catch {
            return Self.classify(error, now: clock.now)
        }
        guard !refused.isEmpty else { return Decision(.complete(.labelsApplied)) }
        let failure = Self.classify(refusal ?? .badRequest(reason: "invalidArgument", message: "refused"), now: clock.now)
        guard case let .fail(code, message) = failure.disposition else { return failure }
        return Decision(.partial(refused: Set(refused), code: code, message: message))
    }

    private func recordProgress(_ group: [OperationItem], done: [String]) {
        guard !done.isEmpty else { return }
        let doneSet = Set(done)
        for op in group {
            let mine = (MailStore.targetIDs(of: op.payload) ?? []).filter { doneSet.contains($0.rawValue) }
            do {
                try store.recordProgress(op.id, done: mine)
            } catch {
                // Not fatal: a retry sends these again, which changes nothing in Gmail
                log.error("progress not recorded for op \(op.id.rawValue): \(AccountSyncer.code(error))")
            }
        }
    }

    static func refusesWholeOp(_ error: GmailError) -> Bool {
        if case .fail = classify(error, now: Date(timeIntervalSince1970: 0), taskCancelled: false).disposition { return true }
        return false
    }

    // One chunk of up to 1000 ids. A 400 for the whole chunk is about the request (an unknown label) or about some of
    // its messages. Gmail says which when it names an id; otherwise one id from each end is tried alone: if both are
    // refused, the request itself is wrong and the error is thrown, so the op fails without searching. Otherwise the
    // refused messages are found by halving. Returns the ids Gmail refused; `applied` gets the ids Gmail changed.
    private func modifyChunk(_ ids: [String], add: [String], remove: [String], refusal: inout GmailError?,
                             applied: inout Set<String>, report: inout PassReport) async throws -> [String] {
        guard !ids.isEmpty else { return [] }
        do {
            report.gmailCalls += 1
            try await api.batchModifyMessages(ids: ids, add: add, remove: remove)
            applied.formUnion(ids)
            return []
        } catch let error as GmailError where Self.isMissing(error) || Self.isMessageRefusal(error) {
            guard ids.count > 1 else { return leaf(ids, error, refusal: &refusal) }
            guard Self.isMessageRefusal(error), !Self.namesAMessage(error) else {
                return try await halve(ids, add: add, remove: remove, refusal: &refusal, applied: &applied, report: &report)
            }
            var probed: [String] = []
            for id in [ids[0], ids[ids.count - 1]] {
                probed += try await search([id], add: add, remove: remove, refusal: &refusal, applied: &applied,
                                           report: &report)
            }
            if probed.count == 2 { throw error }
            let rest = Array(ids[1..<(ids.count - 1)])
            let refusedInRest = try await search(rest, add: add, remove: remove, refusal: &refusal, applied: &applied,
                                                 report: &report)
            return probed + refusedInRest
        }
    }

    // Why: halving down to single ids drops only the missing ones and sets apart only the refused ones; 1000 ids need
    // at most 10 levels. A half Gmail accepts is applied, so it is never counted as refused, whatever its sibling does.
    private func search(_ ids: [String], add: [String], remove: [String], refusal: inout GmailError?,
                        applied: inout Set<String>, report: inout PassReport) async throws -> [String] {
        guard !ids.isEmpty else { return [] }
        do {
            report.gmailCalls += 1
            try await api.batchModifyMessages(ids: ids, add: add, remove: remove)
            applied.formUnion(ids)
            return []
        } catch let error as GmailError where Self.isMissing(error) || Self.isMessageRefusal(error) {
            guard ids.count > 1 else { return leaf(ids, error, refusal: &refusal) }
            return try await halve(ids, add: add, remove: remove, refusal: &refusal, applied: &applied, report: &report)
        }
    }

    private func halve(_ ids: [String], add: [String], remove: [String], refusal: inout GmailError?,
                       applied: inout Set<String>, report: inout PassReport) async throws -> [String] {
        let half = ids.count / 2
        let left = try await search(Array(ids[..<half]), add: add, remove: remove, refusal: &refusal, applied: &applied,
                                    report: &report)
        let right = try await search(Array(ids[half...]), add: add, remove: remove, refusal: &refusal, applied: &applied,
                                     report: &report)
        return left + right
    }

    // One id Gmail answered on its own: a missing message is dropped, a refused one is returned
    private func leaf(_ ids: [String], _ error: GmailError, refusal: inout GmailError?) -> [String] {
        if Self.isMissing(error) {
            log.notice("batchModify dropped a missing message id")
            return []
        }
        refusal = refusal ?? error
        return ids
    }

    static func isMissing(_ error: GmailError) -> Bool {
        if case .notFound = error { return true }
        return false
    }

    // A 400 may name one bad message of the batch; every other permanent error is about the request
    static func isMessageRefusal(_ error: GmailError) -> Bool {
        if case .badRequest = error { return true }
        return false
    }

    // Gmail answers "Invalid id value" for a message id it will not take
    static func namesAMessage(_ error: GmailError) -> Bool {
        guard case let .badRequest(_, message) = error else { return false }
        return message.lowercased().contains("invalid id")
    }

    private func createLabel(_ name: String, report: inout PassReport) async -> Decision {
        do {
            let label = try await context.labels.create(name, report: &report)
            return Decision(.complete(.labelCreated(GmailMapper.labelUpsert(label))))
        } catch {
            return Self.classify(error, now: clock.now)
        }
    }

    // Why: re-checked here, not only when queued, so a stale or hand-made op cannot touch a system or app label
    private func isEditableLabel(_ key: String) -> Bool {
        guard let label = (try? store.label(account: account, key: key)) ?? nil else { return true }
        return label.kind == .user && !label.name.lowercased().hasPrefix(ScheduleLabel.prefix.lowercased())
    }

    private func renameLabel(_ labelID: GmailLabelID, to name: String, report: inout PassReport) async -> Decision {
        guard isEditableLabel(labelID.rawValue) else {
            return Decision(.fail(code: "label_not_editable", message: "only your own labels can be renamed"))
        }
        do {
            report.gmailCalls += 1
            let label = try await api.patchLabel(id: labelID.rawValue, name: name)
            return Decision(.complete(.labelRenamed(GmailMapper.labelUpsert(label))))
        } catch GmailError.notFound {
            // The label is gone in Gmail; the next label sync drops it here
            return Decision(.fail(code: "label_missing", message: "the label no longer exists in Gmail"))
        } catch {
            return Self.classify(error, now: clock.now)
        }
    }

    // A label already gone in Gmail is the state a delete wants, so a 404 completes the op
    private func deleteLabel(_ labelID: GmailLabelID, report: inout PassReport) async -> Decision {
        guard isEditableLabel(labelID.rawValue) else {
            return Decision(.fail(code: "label_not_editable", message: "only your own labels can be deleted"))
        }
        do {
            report.gmailCalls += 1
            do { try await api.deleteLabel(id: labelID.rawValue) } catch GmailError.notFound {}
            return Decision(.complete(.labelDeleted))
        } catch {
            return Self.classify(error, now: clock.now)
        }
    }

    private func deleteDraft(_ draft: DraftID, gmailDraftID: GmailDraftID?, report: inout PassReport) async -> Decision {
        let local = (try? store.draft(draft)) ?? nil
        let target: String?
        do {
            var resolved = gmailDraftID?.rawValue ?? local?.gmailDraftID?.rawValue
            if resolved == nil, let message = local?.gmailMessageID?.rawValue {
                resolved = try await gmailDraft(withMessage: message, report: &report)
            }
            if let resolved {
                report.gmailCalls += 1
                do { try await api.deleteDraft(id: resolved) } catch GmailError.notFound {}
            }
            target = resolved
        } catch {
            return Self.classify(error, now: clock.now)
        }
        let deletedDraftID: GmailDraftID? = target.map { GmailDraftID($0) }
        let messageIDs: [GmailMessageID] = [local?.gmailMessageID].compactMap { $0 }
        let echo: DraftEcho?
        if deletedDraftID != nil || !messageIDs.isEmpty {
            echo = .deleted(gmailDraftID: deletedDraftID, gmailMessageIDs: messageIDs)
        } else {
            echo = nil
        }
        return Decision(.complete(.draftDeleted), draftEcho: echo)
    }

    // A Gmail draft known only by its message: drafts.list names each draft's current message
    private func gmailDraft(withMessage message: String, report: inout PassReport) async throws -> String? {
        var token: String?
        repeat {
            report.gmailCalls += 1
            let page = try await api.listDrafts(pageToken: token, q: nil, maxResults: 500)
            if let found = page.drafts?.first(where: { $0.message?.id == message }) { return found.id }
            token = page.nextPageToken
        } while token != nil
        return nil
    }

    private func apply(_ decision: Decision, to ops: [OperationItem], report: inout PassReport) {
        let now = clock.now
        var completed = 0
        // Why: a coalesced group shares one outcome, so it is recorded in one write transaction, not one per op
        let completionErrors: [OperationID: any Error]
        if case .complete(let outcome) = decision.disposition {
            completionErrors = store.completeOperations(ops.map(\.id), outcome: outcome)
        } else {
            completionErrors = [:]
        }
        for op in ops {
            switch decision.disposition {
            case .complete:
                if let error = completionErrors[op.id] {
                    log.error("complete failed for op \(op.id.rawValue): \(AccountSyncer.code(error))")
                    completionFailed(op, at: now, report: &report)
                } else {
                    report.succeeded += 1
                    completed += 1
                }
            case let .retry(code, message, at, limit):
                if op.attempts + 1 >= limit {
                    failPermanently(op, code: code, message: "gave up after \(op.attempts + 1) attempts", report: &report)
                } else {
                    do {
                        let when = at ?? now.addingTimeInterval(Self.backoff(attempts: op.attempts).timeInterval)
                        try store.fail(op.id, code: code, message: message, retryAt: when)
                        report.retried += 1
                    } catch {
                        log.error("fail(retry) failed for op \(op.id.rawValue): \(AccountSyncer.code(error))")
                    }
                }
            case .release(let at):
                release(op, at: at, report: &report)
            case let .fail(code, message):
                failPermanently(op, code: code, message: message, report: &report)
            case let .partial(refused, code, message):
                finishPartly(op, refused: refused, code: code, message: message, report: &report)
            case let .cancel(code, message):
                do {
                    try store.fail(op.id, code: code, message: message, retryAt: nil)
                    report.cancelled += 1
                    log.notice("op \(op.id.rawValue) (\(op.kind.rawValue)) ended: \(code)")
                } catch {
                    log.error("cancel failed for op \(op.id.rawValue): \(AccountSyncer.code(error))")
                }
            }
        }
        if decision.pauseForReauth {
            state = .pausedNeedsReauth
            try? store.setAccountStatus(account, .needsReauth)
            emit(.accountNeedsReauth(account))
        }
        if case .complete = decision.disposition {
            guard completed > 0 else { return }
            if let echo = decision.draftEcho { recordDraftEcho(echo) }
            if let event = decision.event { emit(event) }
            onApplied(now)
        } else {
            if let event = decision.event { emit(event) }
            if case .sent? = decision.event { onApplied(now) }
            if case .partial = decision.disposition { onApplied(now) }
        }
    }

    private func recordDraftEcho(_ echo: DraftEcho) {
        guard let draftEchoes else { return }
        switch echo {
        case let .uploaded(draftID, entry, replacedMessageID):
            // Why: if the draft was discarded while the upload was in flight, completion queued a delete instead
            guard let row = try? store.draft(draftID), [.editing, .scheduled, .failed].contains(row.state),
                  row.gmailDraftID == entry.gmailDraftID, row.gmailMessageID == entry.gmailMessageID else { return }
            draftEchoes.recordUpload(entry, replacedMessageID: replacedMessageID)
        case let .deleted(gmailDraftID, gmailMessageIDs):
            draftEchoes.recordDeleted(gmailDraftID: gmailDraftID, gmailMessageIDs: gmailMessageIDs)
        }
    }

    // Why: Gmail has the change but the store did not record it; the retry checks Gmail again (a send looks for its
    // sent copy instead of sending twice), so the op neither sits in flight until relaunch nor reports success early
    private func completionFailed(_ op: OperationItem, at now: Date, report: inout PassReport) {
        let message = "applied in Gmail but not recorded on this Mac"
        if case let .sendDraft(draft) = op.payload, let progress = try? store.sendProgress(op.id),
           let sentID = progress.sentMessageID {
            // A send Gmail confirmed retries its full record for a while, so a passing failure still records the copy.
            // A send recorded before sentKnownAt existed starts its while now.
            var since = progress.sentKnownAt
            if since == nil {
                since = (try? store.updateSendProgress(op.id) { $0.sentKnownAt = now })?.sentKnownAt
            }
            if now.timeIntervalSince(since ?? op.createdAt) < Self.sentRecordRetry.timeInterval {
                retryCompletion(op, message: message, at: now, report: &report)
            } else {
                finishUnrecordedSend(op, draft: draft, sentID: sentID, message: message, at: now, report: &report)
            }
            return
        }
        let limit = op.kind == .sendDraft ? Self.maxSendAttempts : Self.maxAttempts
        guard op.attempts + 1 < limit else {
            failPermanently(op, code: "complete_failed", message: message, report: &report)
            return
        }
        retryCompletion(op, message: message, at: now, report: &report)
    }

    private func retryCompletion(_ op: OperationItem, message: String, at now: Date, report: inout PassReport) {
        do {
            let when = now.addingTimeInterval(Self.backoff(attempts: op.attempts).timeInterval)
            try store.fail(op.id, code: "complete_failed", message: message, retryAt: when)
            report.retried += 1
        } catch {
            log.error("fail(retry) failed for op \(op.id.rawValue): \(AccountSyncer.code(error))")
        }
    }

    // Why: the full record kept failing for a day. The send ends with the smallest write, the op and the draft marked
    // sent, and the copy arrives with the next sync, so the draft is not "sending" for good. If even that write fails,
    // the send fails: "Send again" completes it from the recorded copy and never calls drafts.send.
    private func finishUnrecordedSend(_ op: OperationItem, draft: DraftID, sentID: String, message: String, at now: Date,
                                      report: inout PassReport) {
        let row = (try? store.draft(draft)) ?? nil
        do {
            try store.fail(op.id, code: MailStore.sentUnrecorded,
                           message: "sent; the sent copy arrives with the next sync", retryAt: nil)
        } catch {
            log.error("short record failed for op \(op.id.rawValue): \(AccountSyncer.code(error))")
            failPermanently(op, code: "complete_failed", message: message, report: &report)
            return
        }
        // Only an op this call ended, whose draft it marked sent, is announced as sent
        let ended = (try? store.operation(op.id)) ?? nil
        guard ended?.status == .cancelled, ended?.lastErrorCode == MailStore.sentUnrecorded,
              ((try? store.draft(draft)) ?? nil)?.state == .sent else {
            log.notice("op \(op.id.rawValue): ended elsewhere before its short record")
            return
        }
        report.cancelled += 1
        log.notice("op \(op.id.rawValue): sent, but its copy was not recorded; ended as sent")
        if let gmailDraftID = row?.gmailDraftID {
            recordDraftEcho(.deleted(gmailDraftID: gmailDraftID, gmailMessageIDs: [row?.gmailMessageID].compactMap { $0 }))
        }
        emit(.sent(draft, GmailMessageID(sentID)))
        onApplied(now)
    }

    public static func backoff(attempts: Int) -> Duration {
        let seconds = min(5 * pow(2, Double(min(max(attempts, 0), 20))), 600)
        return .seconds(seconds)
    }

    static func nextUTCMidnight(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let start = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: start) ?? date.addingTimeInterval(86_400)
    }

    private func release(_ op: OperationItem, at date: Date, report: inout PassReport) {
        do {
            try store.release(op.id, retryAt: date)
            report.released += 1
        } catch {
            log.error("release failed for op \(op.id.rawValue): \(AccountSyncer.code(error))")
        }
    }

    // Gmail took every message of the op but the refused ones: those fail, and the rest is recorded as done
    private func finishPartly(_ op: OperationItem, refused: Set<String>, code: String, message: String,
                              report: inout PassReport) {
        let targets = MailStore.targetIDs(of: op.payload) ?? []
        let done = targets.filter { !refused.contains($0.rawValue) }
        guard done.count < targets.count else {
            let errors = store.completeOperations([op.id], outcome: .labelsApplied)
            if let error = errors[op.id] {
                log.error("complete failed for op \(op.id.rawValue): \(AccountSyncer.code(error))")
                completionFailed(op, at: clock.now, report: &report)
            } else {
                report.succeeded += 1
            }
            return
        }
        recordProgress([op], done: done.map(\.rawValue))
        failPermanently(op, code: code, message: message, report: &report)
    }

    private func failPermanently(_ op: OperationItem, code: String, message: String, report: inout PassReport) {
        do {
            var waitingSend: DraftID?
            if case let .upsertDraft(draft, _) = op.payload, try store.draft(draft)?.state == .sending { waitingSend = draft }
            let failed = try store.failOperation(op.id, code: code, message: message)
            report.failed += 1
            log.notice("op \(op.id.rawValue) (\(op.kind.rawValue)) failed permanently: \(code)")
            if case let .sendDraft(draft) = op.payload {
                emit(.sendFailed(draft, message))
                return
            }
            if let item = try store.operation(failed) { emit(.operationFailed(item)) }
            if let waitingSend { emit(.sendFailed(waitingSend, message)) }
        } catch {
            log.error("fail failed for op \(op.id.rawValue): \(AccountSyncer.code(error))")
        }
    }
}
