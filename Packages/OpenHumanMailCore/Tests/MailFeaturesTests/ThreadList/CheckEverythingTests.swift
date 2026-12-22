import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

@MainActor
@Suite struct CheckEverythingTests {
    private func loaded(_ store: FakeMailStore, count: Int) async -> ThreadListModel {
        let model = ThreadListModel(data: store, location: .system(.inbox), account: AccountID(1), now: { fixedNow })
        model.start()
        await eventually { model.rows.count == min(count, ThreadListModel.initialLimit) }
        return model
    }

    private func inboxKeys(_ store: FakeMailStore) async throws -> Set<ThreadKey> {
        var keys = Set<ThreadKey>()
        var after: PageCursor?
        repeat {
            let page = try await store.threadPage(.system(.inbox), account: AccountID(1), after: after, limit: 500)
            keys.formUnion(page.rows.map(\.id))
            after = page.next
        } while after != nil
        return keys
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
        model.checkAll()
        model.checkEverything()
        #expect(model.checkingEverything)
        await eventually { !model.checkingEverything && model.checkedCount == 150 }
        #expect(!model.hasUnloadedConversations)
        #expect(model.headerCheck == .all)
        #expect(model.checkEverythingOffer == nil)
        let targets = model.actionTargets
        let place = try await inboxKeys(store)
        #expect(targets.count == 150 && Set(targets) == place)
    }

    @Test func checkEverythingReachesPagedRows() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 2_100, now: fixedNow))
        let model = await loaded(store, count: 2_100)
        model.checkAll()
        #expect(model.checkEverythingOffer == 2_100)
        model.checkEverything()
        await eventually(timeout: .seconds(20)) { !model.checkingEverything && model.checkedCount == 2_100 }
        let place = try await inboxKeys(store)
        #expect(Set(model.actionTargets) == place)
    }

    @Test func mailArrivingAfterTheClickStaysUnchecked() async throws {
        let corpus = FakeCorpus.make(threadCount: 152, now: fixedNow)
        let store = FakeMailStore(corpus: FakeCorpus(account: corpus.account, threads: Array(corpus.threads.dropFirst(2))))
        let model = await loaded(store, count: 150)
        let offered = try await inboxKeys(store)
        model.checkAll()
        model.checkEverything()
        store.insertAtTop(corpus.threads[1])
        await eventually { !model.checkingEverything && model.rows.count == 151 }
        #expect(model.checkedCount == 150, "the conversation that came in during the load is not checked")
        #expect(!model.isChecked(corpus.threads[1].row.id))

        store.insertAtTop(corpus.threads[0])
        await eventually { model.rows.count == 152 }
        #expect(!model.isChecked(corpus.threads[0].row.id), "nor one that came in after")
        #expect(Set(model.actionTargets) == offered)
        #expect(model.headerCheck == .some, "the box no longer claims every conversation")
    }

    @Test func changingTheChecksWhileLoadingCancels() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let model = await loaded(store, count: 150)
        model.checkAll()
        model.checkEverything()
        let first = model.rows[0].id
        model.toggleCheck(first)
        #expect(!model.checkingEverything)
        await eventually { model.rows.count == 150 }
        #expect(model.checkedCount == 99, "the user's own change wins")
        #expect(model.checkEverythingRequest == nil)
    }

    @Test func anActionWhileLoadingCancels() async throws {
        let store = FakeMailStore(corpus: .make(threadCount: 150, now: fixedNow))
        let model = await loaded(store, count: 150)
        model.checkAll()
        model.checkEverything()
        _ = model.applyOptimistic(.markRead(model.actionTargets))
        #expect(!model.checkingEverything && model.checkEverythingRequest == nil)
        await eventually { model.rows.count == 150 }
        #expect(model.checkedCount <= 100, "the rest is not checked after the user acted on the loaded rows")
    }
}
