import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct EngineNetworkTests {
    @Test func onDemandViewsThreadsDraftsBodiesAndRemoteSearch() async throws {
        let h = try await EngineHarness()
        let label = await h.gmail.addUserLabel("Projects")
        let filed = await h.gmail.deliver(subject: "Filed away", body: "Synthetic filed body.", labels: [label])
        let other = await h.gmail.deliver(subject: "Elsewhere", body: "Synthetic body.", labels: [])
        let remote = try await h.gmail.createDraft(rawRFC822: rawDraft(subject: "Synthetic draft"), threadID: nil)
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        try await engine.ensureViewLoaded(.label(h.account, GmailLabelID(label)))
        #expect(try h.store.thread(account: h.account, gmailThreadID: GmailThreadID(filed.threadID)) != nil)
        let ref = try #require(try await engine.fetchThread(account: h.account, gmailThreadID: GmailThreadID(other.threadID)))
        #expect(ref.gmailThreadID.rawValue == other.threadID)
        #expect(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(remote.id)) != nil)

        try await engine.ensureBodies(thread: ref.rowID)
        let message = try #require(try h.store.message(account: h.account, gmailMessageID: GmailMessageID(other.messageID)))
        #expect(try h.store.body(message.id) != nil)
        #expect(try await engine.ensureBody(account: h.account, gmailMessageID: GmailMessageID(other.messageID)))
        try await engine.ensureBody(message: message.id)

        let found = try await engine.remoteSearch("label:Projects", account: h.account, maxResults: 10)
        #expect(found.map(\.gmailThreadID.rawValue) == [filed.threadID])
        let reports = try await engine.syncNow(nil, reason: "test")
        #expect(reports.count == 1 && reports.first?.error == nil)
        await engine.stop()
    }

    @Test func connectivityFollowsRunsReachabilityAndReauth() async throws {
        let h = try await EngineHarness()
        let system = TestSystemEvents()
        let engine = h.engine(systemEvents: system)
        let states = engine.observeConnectivity()
        var iterator = states.makeAsyncIterator()
        #expect(await iterator.next() == [:])
        await engine.start()
        try await h.waitForSyncs(engine)
        let last = try h.store.syncStatus(account: h.account).lastSuccessAt
        try await eventually("online after the first run") {
            engine.connectivity.current[h.account] == .online(syncing: false, lastSyncAt: last)
        }

        system.send(.networkReachable(false))
        try await eventually("offline") {
            if case .offline(since: h.clock.now)? = engine.connectivity.current[h.account] { return true }
            return false
        }
        _ = try await engine.syncNow(h.account, reason: "test")
        #expect(engine.connectivity.current[h.account] == .offline(since: h.clock.now),
                "a run that finishes while the network is down leaves the account offline")
        let drainer = try #require(await engine.drainer(for: h.account))
        let passes = await drainer.passes
        system.send(.networkReachable(true))
        try await eventually("drainer poked") { await drainer.passes > passes }
        try await h.waitForSyncs(engine, 3)
        try await eventually("online again") {
            if case .online(syncing: false, _)? = engine.connectivity.current[h.account] { return true }
            return false
        }

        await h.gmail.failNext(.listHistory, with: .rateLimited(retryAfter: .seconds(120)))
        _ = try? await engine.syncNow(h.account, reason: "test")
        #expect(engine.connectivity.current[h.account] == .rateLimited(until: h.clock.now.addingTimeInterval(120)))

        let events = EngineEvents(engine)
        await h.gmail.failNext(.listHistory, with: .reauthRequired)
        _ = try? await engine.syncNow(h.account, reason: "test")
        #expect(engine.connectivity.current[h.account] == .needsReauth)
        try await eventually("reauth event") {
            events.all.contains { if case .accountNeedsReauth(h.account) = $0 { return true } else { return false } }
        }
        #expect(try h.store.accounts().first?.status == .needsReauth)
        await engine.stop()
    }

    @Test func noPollsOrDrainsRunWhileOfflineAndOneRunsWhenTheNetworkReturns() async throws {
        let h = try await EngineHarness()
        let system = TestSystemEvents()
        let engine = h.engine(systemEvents: system)
        await engine.start()
        try await h.waitForSyncs(engine)
        let runtime = try #require(await engine.runtime(for: h.account))
        let drainer = try #require(await engine.drainer(for: h.account))
        let events = EngineEvents(engine)
        let runs = await runtime.syncer.runCount
        let listHistory = await h.gmail.callCount(.listHistory)

        system.send(.networkReachable(false))
        try await eventually("offline") {
            if case .offline? = engine.connectivity.current[h.account] { return true }
            return false
        }
        h.clock.advance(by: .seconds(60))
        try await eventually("the poll is skipped until the liveness run") {
            await runtime.nextPollAt == h.clock.now.addingTimeInterval(900)
        }
        h.clock.advance(by: .seconds(120))
        h.clock.advance(by: .seconds(600))
        #expect(await runtime.syncer.runCount == runs)
        #expect(await h.gmail.callCount(.listHistory) == listHistory)
        #expect(try h.store.syncStatus(account: h.account).consecutiveFailures == 0)

        let skips = await drainer.offlineSkips
        let passes = await drainer.passes
        let receipt = try await engine.perform(.archive([try h.ref(h.threads[0])]), origin: .app)
        let op = receipt.operationIDs[0]
        try await eventually("the drainer is poked and skips") { await drainer.offlineSkips > skips }
        #expect(await drainer.passes == passes)
        #expect(try h.store.operation(op)?.status == .pending)
        #expect(await h.gmail.callCount(.batchModify) == 0)

        system.send(.networkReachable(true))
        try await eventually("applied once the network is back") { try h.store.operation(op)?.status == .succeeded }
        try await eventually("one sync once the network is back") {
            let ran = await runtime.syncer.runCount == runs + 1
            let armed = await runtime.nextPollAt == h.clock.now.addingTimeInterval(60)
            return ran && armed
        }
        #expect(await drainer.passes > passes)
        #expect(await h.gmail.callCount(.batchModify) == 1)
        #expect(!events.all.contains { if case .syncFailed = $0 { return true } else { return false } })
        await engine.stop()
    }

    @Test func whileOfflineOneLivenessRunGoesOutEveryFifteenMinutes() async throws {
        let h = try await EngineHarness()
        let system = TestSystemEvents()
        let engine = h.engine(systemEvents: system)
        await engine.start()
        try await h.waitForSyncs(engine)
        let runtime = try #require(await engine.runtime(for: h.account))
        let runs = await runtime.syncer.runCount
        let listHistory = await h.gmail.callCount(.listHistory)

        system.send(.networkReachable(false))
        try await eventually("offline") {
            if case .offline? = engine.connectivity.current[h.account] { return true }
            return false
        }
        await h.gmail.failNext(.listHistory, with: .transport(.notConnected), count: 2)
        h.clock.advance(by: .seconds(60))
        try await eventually("the poll is skipped until the liveness run") {
            await runtime.nextPollAt == h.clock.now.addingTimeInterval(900)
        }
        h.clock.advance(by: .seconds(899))
        #expect(await runtime.syncer.runCount == runs)

        h.clock.advance(by: .seconds(1))
        try await eventually("one liveness run, then the failure backoff") {
            let failed = await runtime.failedRuns == 1
            let armed = await runtime.nextPollAt == h.clock.now.addingTimeInterval(120)
            return failed && armed
        }
        #expect(await runtime.syncer.runCount == runs + 1)

        h.clock.advance(by: .seconds(120))
        try await eventually("skipped again until the next liveness run") {
            await runtime.nextPollAt == h.clock.now.addingTimeInterval(780)
        }
        #expect(await runtime.syncer.runCount == runs + 1)

        h.clock.advance(by: .seconds(780))
        try await eventually("the second liveness run") { await runtime.failedRuns == 2 }
        #expect(await runtime.syncer.runCount == runs + 2)
        #expect(await h.gmail.callCount(.listHistory) == listHistory + 2)
        await engine.stop()
    }

    @Test func aSuccessfulSyncResumesAnOutboxPausedByARefusedWrite() async throws {
        let h = try await EngineHarness()
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let drainer = try #require(await engine.drainer(for: h.account))
        await h.gmail.failNext(.batchModify, with: .unauthorized)
        let receipt = try await engine.perform(.archive([try h.ref(h.threads[0])]), origin: .app)
        try await eventually("the outbox pauses") { await drainer.state == .pausedNeedsReauth }
        #expect(try h.store.accounts().first?.status == .needsReauth)
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .pending)

        _ = try await engine.syncNow(h.account, reason: "test")
        try await eventually("the held write goes out") {
            try h.store.operation(receipt.operationIDs[0])?.status == .succeeded
        }
        #expect(await drainer.state == .running)
        #expect(try h.store.accounts().first?.status == .active)
        #expect(!(await h.serverLabels(ofThread: h.threads[0])).contains("INBOX"))
        await engine.stop()
    }

    @Test func aFailedSyncLeavesAPausedOutboxPaused() async throws {
        let h = try await EngineHarness()
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let drainer = try #require(await engine.drainer(for: h.account))
        await h.gmail.failNext(.batchModify, with: .unauthorized)
        let receipt = try await engine.perform(.archive([try h.ref(h.threads[0])]), origin: .app)
        try await eventually("the outbox pauses") { await drainer.state == .pausedNeedsReauth }

        await h.gmail.failNext(.listHistory, with: .server(status: 500, message: "synthetic"))
        _ = try? await engine.syncNow(h.account, reason: "test")
        #expect(await drainer.state == .pausedNeedsReauth)
        #expect(try h.store.accounts().first?.status == .needsReauth)
        #expect(try h.store.operation(receipt.operationIDs[0])?.status == .pending)
        await engine.stop()
    }

    @Test func wakeForegroundRequestsAndForeignOpsMoveThePoll() async throws {
        let h = try await EngineHarness()
        let system = TestSystemEvents()
        let engine = h.engine(systemEvents: system)
        await engine.start()
        try await h.waitForSyncs(engine)

        system.send(.didWake)
        try await h.waitForSyncs(engine, 2)
        try h.store.setSetting(SettingKey<Int?>.syncRequestAt, 1, scope: .global)
        try await h.waitForSyncs(engine, 3)

        let runtime = try #require(await engine.runtime(for: h.account))
        try await eventually("poll armed") { await runtime.nextPollAt == h.clock.now.addingTimeInterval(60) }
        system.send(.didResignActive)
        try await eventually("in the background") { await !runtime.active }
        h.clock.advance(by: .seconds(60))
        try await h.waitForSyncs(engine, 4)
        try await eventually("next poll in 180 s") { await runtime.nextPollAt == h.clock.now.addingTimeInterval(180) }
        system.send(.didBecomeActive)
        try await h.waitForSyncs(engine, 5)
        try await eventually("next poll in 60 s") { await runtime.nextPollAt == h.clock.now.addingTimeInterval(60) }

        let cli = h.engine(role: .localClient, factory: .some(nil))
        let receipt = try await cli.perform(.archive([try h.ref(h.threads[0])]), origin: .cli)
        try await eventually("the app's drainer claimed the CLI's op") {
            try h.store.operation(receipt.operationIDs[0])?.status == .failed
        }
        #expect(try h.store.operation(receipt.operationIDs[0])?.lastErrorCode == "not_applied_outside_app")
        #expect(await h.serverLabels(ofThread: h.threads[0]).contains("INBOX"))
        await engine.stop()
    }

    @Test func activationDoesNotRefreshFreshLabels() async throws {
        let h = try await EngineHarness()
        let system = TestSystemEvents()
        let engine = h.engine(schedulers: [], systemEvents: system)
        await engine.start()
        try await h.waitForSyncs(engine)
        let runtime = try #require(await engine.runtime(for: h.account))
        let base = await h.gmail.callCount(.listLabels)
        try #require(base > 0)

        system.send(.didResignActive)
        for run in 2...6 {
            system.send(.didBecomeActive)
            system.send(.didResignActive)
            try await h.waitForSyncs(engine, run)
            try await eventually("activation label refresh settled") {
                guard await !runtime.active else { return false }
                return await engine.activationLabelRefreshes.isEmpty
            }
        }

        #expect(await h.gmail.callCount(.listLabels) == base)
        await engine.stop()
    }

    @Test func activationRefreshesStaleLabelsOnce() async throws {
        let h = try await EngineHarness()
        let recorder = RecordingGmail(h.gmail)
        let system = TestSystemEvents()
        let engine = h.engine(schedulers: [], factory: FixedGmailFactory(api: recorder), systemEvents: system)
        await engine.start()
        try await h.waitForSyncs(engine)
        let runtime = try #require(await engine.runtime(for: h.account))
        let base = await h.gmail.callCount(.listLabels)
        let gate = AsyncGate()
        recorder.setHook { call, count in
            if call.method == .listLabels && count == base + 1 { await gate.wait() }
        }

        h.clock.advance(by: .seconds(601))
        system.send(.didBecomeActive)
        system.send(.didBecomeActive)
        system.send(.didResignActive)
        do {
            defer { gate.open() }
            try await eventually("both activations handled while the stale refresh is held") {
                let active = await runtime.active
                return !active && gate.waiting == 1
            }
        }

        try await h.waitForSyncs(engine, 2)
        try await eventually("activation label refresh settled") { await engine.activationLabelRefreshes.isEmpty }
        #expect(await h.gmail.callCount(.listLabels) == base + 1)
        await engine.stop()
    }

    @Test func aSyncRunsThreeSecondsAfterEveryAppliedOp() async throws {
        let h = try await EngineHarness(threads: 4)
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        h.clock.advance(by: .seconds(60))
        try await h.waitForSyncs(engine, 2)
        let runtime = try #require(await engine.runtime(for: h.account))

        func expectSyncAfter(_ kind: OperationKind, _ act: () async throws -> Void) async throws {
            let before = Set(try h.ops().map(\.id))
            try await act()
            try await eventually("\(kind.rawValue) applied") {
                let new = try h.ops().filter { !before.contains($0.id) }
                return new.contains { $0.kind == kind } && new.allSatisfy { $0.status == .succeeded }
            }
            let due = h.clock.now.addingTimeInterval(3)
            try await eventually("\(kind.rawValue): sync armed 3 s later") { await runtime.syncSoonAt == due }
            let runs = await runtime.completedRuns
            h.clock.advance(to: due)
            try await eventually("\(kind.rawValue): synced") {
                let ran = await runtime.completedRuns > runs
                let idle = await runtime.nextPollAt != nil
                return ran && idle
            }
        }

        try await expectSyncAfter(.modifyLabels) { _ = try await engine.perform(.archive([try h.ref(h.threads[0])]), origin: .app) }
        try await expectSyncAfter(.trash) { _ = try await engine.perform(.trash([try h.ref(h.threads[1])]), origin: .app) }
        let draft = try await engine.newDraft(account: h.account, mode: .new, replyTo: nil, origin: .user,
                                              initial: DraftContent(to: [EmailAddress(email: "bob@example.invalid")], cc: [],
                                                                    bcc: [], subject: "Synthetic draft",
                                                                    bodyHTML: "<p>Synthetic body.</p>", attachments: []))
        try await expectSyncAfter(.upsertDraft) { try await engine.flushDraft(draft.id) }
        try await expectSyncAfter(.deleteDraft) { try await engine.discardDraft(draft.id) }
        let remote = try await h.gmail.createDraft(rawRFC822: rawDraft(subject: "Synthetic send"), threadID: nil)
        let clean = try #require(try await engine.fetchDraft(account: h.account, gmailDraftID: GmailDraftID(remote.id)))
        try await expectSyncAfter(.sendDraft) {
            let receipt = try await engine.send(clean, authorization: .userConfirmed, undoWindow: .zero)
            h.advancePast(receipt)
        }
        try await expectSyncAfter(.createLabel) {
            _ = try await engine.createLabel(account: h.account, name: "Synthetic", applyTo: [try h.ref(h.threads[2])])
        }
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        await engine.stop()
    }

    @Test func aLateSyncSoonForOpsAppliedTogetherKeepsTheDueSync() async throws {
        let h = try await EngineHarness()
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let runtime = try #require(await engine.runtime(for: h.account))
        let applied = h.clock.now
        let due = applied.addingTimeInterval(3)
        await runtime.syncSoon(after: applied)
        #expect(await runtime.syncSoonAt == due)
        let runs = await runtime.completedRuns
        h.clock.advance(to: due)
        await runtime.syncSoon(after: applied)
        #expect((await runtime.syncSoonAt ?? due) == due)
        try await eventually("synced at the first deadline") {
            let ran = await runtime.completedRuns > runs
            let idle = await runtime.nextPollAt != nil
            return ran && idle
        }
        await engine.stop()
    }
}

@Suite struct EngineQuotaTests {
    @Test func theBackfillPaceIsHalfTheClientsBudgetAndTheHorizonsComeFromSettings() async throws {
        let h = try await EngineHarness()
        try h.store.setSetting(.bodyHorizonDays, 30, scope: .global)
        try h.store.setSetting(.metadataHorizonDays, 365, scope: .global)
        let engine = h.engine()
        await engine.start()
        try await h.waitForSyncs(engine)
        let runtime = try #require(await engine.runtime(for: h.account))
        let settings = await runtime.syncer.settings
        #expect(settings.backfillUnitsPerMinute == engineGmailConfig.unitsPerMinute / 2)
        #expect(settings.bodyHorizon == .seconds(30 * 86_400))
        #expect(settings.metadataHorizon == .seconds(365 * 86_400))
        #expect(GmailClientConfig(userAgent: "x").unitsPerMinute / 2 == 3_000)
        await engine.stop()
    }
}
