import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

@MainActor
@Suite struct CheckEverythingTests {
    private func loaded(_ data: any MailDataSource, count: Int) async -> ThreadListModel {
        let model = ThreadListModel(data: data, location: .system(.inbox), account: AccountID(1), now: { fixedNow })
        model.start()
        await eventually { model.rows.count == min(count, ThreadListModel.initialLimit) }
        return model
    }

    private func inboxKeys(_ store: FakeMailStore) async throws -> Set<ThreadKey> {
        Set(try await store.threadKeys(.system(.inbox), account: AccountID(1), limit: .max))
    }

    private func store(_ corpus: FakeCorpus, without dropped: [FakeCorpus.Thread]) -> FakeMailStore {
        let skip = Set(dropped.map(\.row.id))
        return FakeMailStore(corpus: FakeCorpus(account: corpus.account, threads: corpus.threads.filter { !skip.contains($0.row.id) }))
    }

    @Test func checkingTheLoadedRowsSaysHowManyOfThePlaceAreChecked() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let model = await loaded(store, count: 150)
        model.checkAll()
        #expect(model.checkedCount == 100, "only the loaded rows are checked")
        #expect(model.hasUnloadedConversations)
        #expect(model.conversationTotal == 150)
        #expect(model.checkEverythingOffer == 150, "the rest of the place is offered")
        #expect(model.actionTargets.count == 100)

        model.toggleCheck(model.rows[0].id)
        #expect(model.checkEverythingOffer == nil, "offered only while every loaded row is checked")
    }

    @Test func checkEverythingTargetsExactlyThePlace() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let model = await loaded(store, count: 150)
        var ended: [CheckEverythingOutcome] = []
        model.onCheckEverythingEnded = { ended.append($0) }
        model.checkAll()
        model.checkEverything()
        #expect(model.checkingEverything)
        await eventually { !model.checkingEverything && model.checkedCount == 150 }
        #expect(!model.hasUnloadedConversations)
        #expect(model.headerCheck == .all)
        #expect(model.checkEverythingOffer == nil)
        #expect(Set(model.actionTargets) == (try await inboxKeys(store)))
        #expect(ended.map(\.kind) == [.finished] && ended.first?.checked == 150)
        #expect(ended.first?.spoken == "150 checked" && ended.first?.notice == nil)
    }

    /// The set is the place's keys read at the click: a conversation that joins mid-list later is not checked, and
    /// one from the part not yet loaded that moves to the top with a reply still is.
    @Test func theCheckedSetIsThePlaceAtTheClick() async throws {
        let corpus = FakeCorpus.make(threadCount: 151, now: fixedNow)
        let late = corpus.threads[140]
        let store = store(corpus, without: [late])
        let source = GatedSource(base: store)
        let model = await loaded(source, count: 150)
        let offered = try await inboxKeys(store)
        let replied = try #require(offered.first { model.index(of: $0) == nil })
        model.checkAll()
        source.holdKeys(true)
        model.checkEverything()
        await eventually { source.keysRead }

        store.insertAtTop(late)
        store.deliverMessage(account: AccountID(1), to: replied, from: EmailAddress(email: "a@example.com"))
        await eventually { model.rows.count == 151 && model.rows.first?.id == replied }
        source.holdKeys(false)
        await eventually { !model.checkingEverything }

        #expect(model.checkedCount == 150)
        #expect(!model.isChecked(late.row.id), "joined after the click")
        #expect(model.isChecked(replied), "was in the place at the click")
        #expect(Set(model.actionTargets) == offered)
        #expect(model.headerCheck == .some)
    }

    /// A place that grows by more than a page during the load still settles, on exactly the keys read at the click.
    /// Rows from pages past the live window follow the place after that.
    @Test func aPlaceThatGrowsDuringTheLoadStillSettles() async throws {
        let corpus = FakeCorpus.make(threadCount: 3_010, now: fixedNow)
        let newer = Array(corpus.threads.prefix(1_000))
        let store = store(corpus, without: newer)
        let source = GatedSource(base: store)
        let model = await loaded(source, count: 2_010)
        model.everythingRefreshPause = {}
        model.checkAll()
        #expect(model.checkEverythingOffer == 2_010)
        source.holdPages(true)
        model.checkEverything()
        await eventually { model.checkEverythingRequest?.keys != nil }
        let offered = try #require(model.checkEverythingRequest?.keys)
        store.insertAtTop(newer)
        source.holdPages(false)

        await eventually { !model.checkingEverything }
        #expect(model.checkEverythingOutcome?.kind == .finished)
        #expect(model.checkedCount == 2_010 && Set(model.actionTargets) == offered)
        #expect(model.holdsEverything)

        let gone = try #require(model.rows.last?.id)
        #expect(model.isChecked(gone))
        store.removeThreads([gone])
        await eventually { !model.isChecked(gone) && model.index(of: gone) == nil }
        #expect(model.checkedCount == 2_009 && !model.actionTargets.contains(gone), "a conversation that left is not acted on")
    }

    /// Under 2,000, new mail that pushes checked rows past the live window must not uncheck them.
    @Test func newMailKeepsTheWholePlaceChecked() async throws {
        let corpus = FakeCorpus.make(threadCount: 2_010, now: fixedNow)
        let newer = Array(corpus.threads.prefix(1_860))
        let store = store(corpus, without: newer)
        let model = await loaded(store, count: 150)
        model.checkAll()
        model.checkEverything()
        await eventually { !model.checkingEverything && model.checkedCount == 150 }
        let checked = Set(model.actionTargets)

        store.insertAtTop(newer)
        await eventually { model.rows.count == 2_010 && !model.hasUnloadedConversations }
        #expect(model.checkedCount == 150, "rows pushed past the window stay checked")
        #expect(Set(model.actionTargets) == checked)
    }

    @Test func changingTheChecksWhileLoadingCancels() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let model = await loaded(store, count: 150)
        model.checkAll()
        model.checkEverything()
        let first = model.rows[0].id
        model.toggleCheck(first)
        #expect(!model.checkingEverything)
        await eventually { model.rows.count == 150 && model.checkEverythingRequest == nil }
        #expect(model.checkedCount == 99, "the user's own change wins")
        #expect(model.checkEverythingOutcome?.kind == .stopped)
        #expect(model.checkEverythingOutcome?.spoken == "Select all stopped. 99 checked")
    }

    @Test func anActionWhileLoadingCancels() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let model = await loaded(store, count: 150)
        model.checkAll()
        let loaded = Set(model.actionTargets)
        model.checkEverything()
        _ = model.applyOptimistic(.markRead(model.actionTargets))
        #expect(!model.checkingEverything && model.checkEverythingRequest == nil)
        await eventually { model.rows.count == 150 }
        #expect(model.checkedCount == 100, "the checks stay those the action ran on")
        #expect(model.rows.allSatisfy { model.isChecked($0.id) == loaded.contains($0.id) }, "the rest stay unchecked")
    }

    @Test func noOfferPastTheCap() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let model = await loaded(store, count: 150)
        model.checkEverythingCap = 149
        model.checkAll()
        #expect(model.checkEverythingOffer == nil)
        model.checkEverything()
        #expect(model.checkEverythingRequest == nil && model.checkedCount == 100)
        model.checkEverythingCap = 150
        #expect(model.checkEverythingOffer == 150)
    }

    @Test func aPlaceThatGrewPastTheCapIsRefused() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let source = GatedSource(base: store)
        let model = await loaded(source, count: 150)
        model.checkEverythingCap = 150
        model.checkAll()
        source.extraKeys = 1
        model.checkEverything()
        await eventually { model.checkEverythingRequest == nil }
        #expect(model.checkEverythingOutcome?.kind == .tooMany)
        #expect(model.checkedCount == 100)
        #expect(model.checkEverythingOutcome?.notice == "Select all covers up to 10,000. 100 checked.")
    }

    @Test func aFailedLoadSaysSoAndKeepsTheLoadedChecks() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 2_050, now: fixedNow))
        let source = GatedSource(base: store)
        source.failPages = true
        let model = await loaded(source, count: 2_050)
        var ended: [CheckEverythingOutcome] = []
        model.onCheckEverythingEnded = { ended.append($0) }
        model.checkAll()
        let loaded = Set(model.actionTargets)
        model.checkEverything()
        await eventually { model.checkEverythingRequest == nil }
        #expect(ended.map(\.kind) == [.failed])
        #expect(ended.first?.notice == "Couldn't load every conversation. 100 checked.")
        #expect(Set(model.actionTargets) == loaded)
        #expect(!model.holdsEverything)
    }

    @Test func aKeysReadFailureEndsTheLoad() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let source = GatedSource(base: store)
        source.failKeys = true
        let model = await loaded(source, count: 150)
        model.checkAll()
        model.checkEverything()
        await eventually { model.checkEverythingRequest == nil }
        #expect(model.checkEverythingOutcome?.kind == .failed && model.checkedCount == 100)
    }

    @Test func aLoadThatNeverSettlesTimesOut() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let source = GatedSource(base: store)
        let model = await loaded(source, count: 150)
        model.checkEverythingTimeout = .milliseconds(50)
        model.checkAll()
        source.holdKeys(true)
        model.checkEverything()
        await eventually { model.checkEverythingRequest == nil }
        #expect(model.checkEverythingOutcome?.kind == .failed && model.checkedCount == 100)
        source.holdKeys(false)
    }

    /// Held place, new mail on top and older mail below: the list loads only until every check is back in it.
    @Test func aHeldPlaceLoadsOnlyUntilEveryCheckIsIn() async throws {
        let corpus = FakeCorpus.make(threadCount: 5_650, now: fixedNow)
        let newer = Array(corpus.threads[0..<2_500]), held = Array(corpus.threads[2_500..<2_650])
        let older = Array(corpus.threads[2_650...])
        let store = store(corpus, without: newer + older)
        let model = await loaded(store, count: 150)
        model.everythingRefreshPause = {}
        model.checkAll()
        model.checkEverything()
        await eventually { !model.checkingEverything && model.checkedCount == 150 }

        store.insertAtTop(newer + older)
        await eventually { model.conversationTotal == 5_650 && held.allSatisfy { model.index(of: $0.row.id) != nil } }
        #expect(model.checkedCount == 150 && model.holdsEverything, "pushed down, not gone")
        #expect(model.hasUnloadedConversations)
        #expect(model.requestedThrough <= 3_000, "no paging past the last check")
        #expect(model.rows.count < 5_650)

        let gone = held[10].row.id
        store.removeThreads([gone])
        await eventually { !model.isChecked(gone) }
        #expect(model.checkedCount == 149 && !model.actionTargets.contains(gone), "a conversation that left is not acted on")
        #expect(model.holdsEverything)
    }

    /// A held place that grows past the bound is let go: the checks shrink to the loaded rows, and the user is told.
    @Test func aHeldPlaceThatGrowsPastTheBoundLetsGo() async throws {
        let corpus = FakeCorpus.make(threadCount: 5_100, now: fixedNow)
        let newer = Array(corpus.threads[0..<1_950]), held = Array(corpus.threads[1_950..<2_100])
        let older = Array(corpus.threads[2_100...])
        let store = store(corpus, without: newer + older)
        let model = await loaded(store, count: 150)
        model.checkEverythingRowLimit = 2_500
        var ended: [CheckEverythingOutcome] = []
        model.onCheckEverythingEnded = { ended.append($0) }
        model.checkAll()
        model.checkEverything()
        await eventually { !model.checkingEverything && model.checkedCount == 150 }
        let settledThrough = model.requestedThrough

        store.insertAtTop(newer + older)
        await eventually { !model.holdsEverything }
        #expect(ended.map(\.kind) == [.finished, .failed])
        #expect(model.checkedCount == 50, "only the checks still loaded stay")
        #expect(ended.last?.notice == "Couldn't load every conversation. 50 checked.")
        #expect(model.requestedThrough == settledThrough, "the place past the bound is not paged in")
        #expect(held.prefix(50).allSatisfy { model.isChecked($0.row.id) })
    }

    /// Pages past the live window are read again at most once per pause while the place stays checked.
    @Test func theRefreshOfAHeldPlaceIsPaced() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 2_600, now: fixedNow))
        let model = await loaded(store, count: 2_600)
        let gate = PauseGate()
        model.everythingRefreshPause = gate.pause
        model.checkAll()
        model.checkEverything()
        await eventually { !model.checkingEverything && model.checkedCount == 2_600 && gate.pauses == 1 }

        let live = model.rows[10].id, tail = try #require(model.rows.last?.id)
        store.removeThreads([live, tail])
        await eventually { model.index(of: live) == nil }
        #expect(model.index(of: tail) != nil, "the page past the window waits for the pause")

        gate.hold(false)
        await eventually { model.index(of: tail) == nil && gate.pauses == 2 }
        #expect(!model.isChecked(tail) && !model.isChecked(live))
    }

    /// Unchecking a row while the place loads ends the load at once, said together with the new count.
    @Test func uncheckingStopsTheLoadInOneAnnouncement() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let model = await loaded(store, count: 150)
        var ended: [CheckEverythingOutcome] = []
        model.onCheckEverythingEnded = { ended.append($0) }
        model.checkAll()
        model.checkEverything()
        model.toggleCheck(model.rows[0].id)
        #expect(model.stopCheckEverythingForChecks())
        #expect(ended.map(\.kind) == [.stopped] && ended.first?.announced == true)
        #expect(!model.stopCheckEverythingForChecks(), "ends once")
    }
}

/// Forwards to a fake store, with the place's keys read at once but delivered when released, pages that can be
/// held or fail, and extra keys for a place that outgrew the cap.
private final class GatedSource: MailDataSource, @unchecked Sendable {
    private let base: FakeMailStore
    private let lock = NSLock()
    private let keysGate = CheckGate()
    private let pagesGate = CheckGate()
    private var read = false
    var failPages: Bool {
        get { lock.withLock { pagesFail } }
        set { lock.withLock { pagesFail = newValue } }
    }
    var failKeys: Bool {
        get { lock.withLock { keysFail } }
        set { lock.withLock { keysFail = newValue } }
    }
    var extraKeys: Int {
        get { lock.withLock { extra } }
        set { lock.withLock { extra = newValue } }
    }
    private var pagesFail = false
    private var keysFail = false
    private var extra = 0

    init(base: FakeMailStore) { self.base = base }

    var keysRead: Bool { lock.withLock { read } }
    func holdKeys(_ on: Bool) { keysGate.hold(on) }
    func holdPages(_ on: Bool) { pagesGate.hold(on) }

    func accounts() -> AsyncThrowingStream<[Account], Error> { base.accounts() }
    func threadWindow(_ location: MailLocation, account: AccountID, limit: Int) -> AsyncThrowingStream<ThreadListWindow, Error> {
        base.threadWindow(location, account: account, limit: limit)
    }
    func threadPage(_ location: MailLocation, account: AccountID, after: PageCursor?,
                    limit: Int) async throws -> (rows: [ThreadRow], next: PageCursor?) {
        try await pagesGate.passed()
        if failPages { throw MailPortError.unavailable("busy") }
        return try await base.threadPage(location, account: account, after: after, limit: limit)
    }
    func threadKeys(_ location: MailLocation, account: AccountID, limit: Int) async throws -> [ThreadKey] {
        if failKeys { throw MailPortError.unavailable("busy") }
        var keys = try await base.threadKeys(location, account: account, limit: limit)
        for i in 0..<extraKeys {
            keys.append(ThreadKey(account: account, rowID: 1_000_000 + Int64(i), gmailThreadID: GmailThreadID("extra-\(i)")))
        }
        lock.withLock { read = true }
        try await keysGate.passed()
        return keys
    }
    func threadDetail(_ key: ThreadKey) -> AsyncThrowingStream<ConversationDetail?, Error> { base.threadDetail(key) }
    func body(_ key: MessageKey) -> AsyncThrowingStream<BodyLoadState, Error> { base.body(key) }
}

/// The pause between refreshes of a held place, as a gate the test opens; it counts the pauses begun.
final class PauseGate: @unchecked Sendable {
    private let gate = CheckGate()
    private let lock = NSLock()
    private var begun = 0

    init(held: Bool = true) { gate.hold(held) }

    var pauses: Int { lock.withLock { begun } }
    func hold(_ on: Bool) { gate.hold(on) }

    var pause: @Sendable () async -> Void {
        { [self] in
            lock.withLock { begun += 1 }
            try? await gate.passed()
        }
    }
}

/// A gate callers wait at while it is held. Releasing it resumes every waiter; cancelling a waiter ends its wait.
final class CheckGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func hold(_ on: Bool) {
        let resumed: [CheckedContinuation<Void, Error>] = lock.withLock {
            held = on
            guard !on else { return [] }
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in resumed { waiter.resume() }
    }

    func passed() async throws {
        while lock.withLock({ held }) {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let outcome: Result<Void, Error>? = lock.withLock {
                        if Task.isCancelled { return .failure(CancellationError()) }
                        if !held { return .success(()) }
                        waiters[id] = continuation
                        return nil
                    }
                    if let outcome { continuation.resume(with: outcome) }
                }
            } onCancel: {
                let waiter = self.lock.withLock { self.waiters.removeValue(forKey: id) }
                waiter?.resume(throwing: CancellationError())
            }
        }
    }
}
