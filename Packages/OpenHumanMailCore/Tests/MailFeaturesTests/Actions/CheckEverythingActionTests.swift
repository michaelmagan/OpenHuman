import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

/// While "Select all" for the whole place loads, no action or picker may act on the part already checked.
@MainActor
@Suite struct CheckEverythingActionTests {
    private func selecting(_ corpus: FakeCorpus = .make(threadCount: 150, now: fixedNow),
                           in location: MailLocation = .system(.inbox)) async throws -> (ActionFixture, ThreadListModel) {
        let f = ActionFixture(corpus: corpus, location: location)
        await f.loaded(100)
        let list = try #require(f.router.list)
        list.attach(selection: try #require(f.router.active).selection)
        try #require(list.hasUnloadedConversations)
        list.checkAll()
        return (f, list)
    }

    @Test func actionsWaitWhileSelecting() async throws {
        let (f, list) = try await selecting()
        let checked = Set(list.actionTargets)
        list.checkEverything()
        #expect(list.checkingEverything)
        #expect(f.registry.availability(.markDone, host: f.router) == .disabled(.stillSelecting))
        #expect(f.registry.perform(.markDone, source: .keyboard, host: f.router), "refused out loud")
        #expect(f.registry.perform(.label, source: .palette, host: f.router))
        #expect(f.registry.perform(.move, source: .menu, host: f.router))
        #expect(f.presenter.shown.isEmpty, "no picker opens with part of the place")
        #expect(f.toastMessages.contains("Still selecting…"))
        #expect(list.checkingEverything && Set(list.actionTargets) == checked, "nothing acted")
        #expect(f.registry.availability(.toggleCheck, host: f.router) == .enabled, "the checks can still change")

        await eventually { !list.checkingEverything }
        #expect(list.checkedCount == 150)
        #expect(f.registry.availability(.markDone, host: f.router) == .enabled)
    }

    @Test func aPickerOpenedBeforeSelectAllDoesNotActOnTheOldChecks() async throws {
        let (f, list) = try await selecting(.rich(threadCount: 200, now: fixedNow), in: .system(.allMail))
        let state = try #require(f.router.active)
        await eventually { state.labels.contains { $0.displayName == "Clients" } }
        let clients = try #require(state.labels.first { $0.displayName == "Clients" })
        // What a picker opened now holds: the loaded checks
        let targets = list.actionTargets
        #expect(targets.count == 100)
        let before = Dictionary(uniqueKeysWithValues: targets.map { ($0, f.store.labelNames(of: $0)) })

        list.checkEverything()
        #expect(f.registry.threadActions?.setLabels(targets, add: [clients], remove: [], host: f.router) == nil)
        #expect(f.toastMessages.contains("Still selecting…"))
        await eventually { !list.checkingEverything && list.checkedCount > 100 }
        let all = list.actionTargets
        #expect(all.count == list.conversationTotal)

        #expect(f.registry.threadActions?.setLabels(targets, add: [clients], remove: [], host: f.router) == nil)
        #expect(f.registry.threadActions?.move(targets, to: clients, host: f.router) == nil)
        #expect(f.toastMessages.contains("The checks changed. Nothing was changed."))
        #expect(list.actionTargets == all, "the checks the header shows are kept")
        #expect(targets.allSatisfy { f.store.labelNames(of: $0) == before[$0] }, "nothing was labeled")

        await f.registry.threadActions?.setLabels(all, add: [clients], remove: [], host: f.router)?.value
        #expect(all.allSatisfy { f.store.labelNames(of: $0).contains("Clients") }, "a pick on the whole set runs")
    }

    /// Pages past the live window are read again only now and then, so an action matches its targets with the place
    /// first: a conversation another device moved out just before is left alone.
    @Test(arguments: [ActionID.trash, .spam])
    func anActionLeavesAloneWhatLeftThePlace(_ action: ActionID) async throws {
        let (f, list) = try await selecting(.make(threadCount: 2_600, now: fixedNow))
        let gate = PauseGate()
        list.everythingRefreshPause = gate.pause
        list.checkEverything()
        await eventually { !list.checkingEverything && list.checkedCount == 2_600 }
        let destination: MailLocation = action == .trash ? .system(.trash) : .system(.spam)
        let account = try #require(list.rows.first?.id.account)
        let before = Set(try await f.store.threadKeys(destination, account: account, limit: .max))
        let left = try #require(list.rows.last?.id)
        _ = try await f.store.apply(.markDone([left]))
        #expect(list.isChecked(left) && list.actionTargets.contains(left), "its page is not read again yet")
        let others = Set(list.actionTargets).subtracting([left])

        #expect(await f.run(action))
        let after = Set(try await f.store.threadKeys(destination, account: account, limit: .max))
        #expect(!after.contains(left), "left alone")
        #expect(after.subtracting(before) == others, "the rest acted on")
        #expect(f.toastMessages.contains("1 conversation had already left and was not changed."))
        gate.hold(false)
    }

    /// A picker opened on the whole place, then the user unchecks one: the pick is refused, not run on the old set.
    @Test func aPickAfterTheChecksChangedIsRefused() async throws {
        let (f, list) = try await selecting(.rich(threadCount: 200, now: fixedNow), in: .system(.allMail))
        let state = try #require(f.router.active)
        await eventually { state.labels.contains { $0.displayName == "Clients" } }
        let clients = try #require(state.labels.first { $0.displayName == "Clients" })
        list.checkEverything()
        await eventually { !list.checkingEverything && list.checkedCount > 100 }
        let picked = list.actionTargets
        let before = Dictionary(uniqueKeysWithValues: picked.map { ($0, f.store.labelNames(of: $0)) })

        list.toggleCheck(picked[0])
        #expect(!list.holdsEverything)
        #expect(f.registry.threadActions?.setLabels(picked, add: [clients], remove: [], host: f.router) == nil)
        #expect(f.registry.threadActions?.move(picked, to: clients, host: f.router) == nil)
        #expect(f.toastMessages.contains("The checks changed. Nothing was changed."))
        #expect(picked.allSatisfy { f.store.labelNames(of: $0) == before[$0] }, "nothing was labeled")

        let current = list.actionTargets
        await f.registry.threadActions?.setLabels(current, add: [clients], remove: [], host: f.router)?.value
        #expect(current.allSatisfy { f.store.labelNames(of: $0).contains("Clients") }, "a pick on the current checks runs")
    }
}
