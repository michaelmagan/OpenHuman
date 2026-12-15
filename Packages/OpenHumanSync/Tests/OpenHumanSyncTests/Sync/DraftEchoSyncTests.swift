import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct DraftEchoSyncTests {
    private struct EchoHarness {
        let write: WriteHarness
        let echoes: DraftEchoCache
        let syncer: AccountSyncer
        let drainer: OperationDrainer

        init(settings: SyncSettings = SyncSettings(), clock: any OHClock = InstantClock(now: testNow)) async throws {
            write = try await WriteHarness(clock: clock)
            echoes = DraftEchoCache()
            syncer = AccountSyncer(account: write.account, store: write.store, api: write.gmail, clock: write.clock,
                                   settings: settings, draftEchoes: echoes)
            drainer = OperationDrainer(account: write.account, store: write.store, api: write.gmail, clock: write.clock,
                                       storeClock: write.clock, ownerID: "test-owner", draftEchoes: echoes)
        }
    }

    @Test func autosaveCreateAndUpdateSkipEchoFetchesAndPopulateLocalState() async throws {
        let h = try await EchoHarness()
        let draftID = try h.write.newDraft(subject: "Quarterly plan", html: "<p>First draft.</p>")
        let first = try await h.write.upload(draftID, drainer: h.drainer)
        let gmailDraftID = try #require(first.gmailDraftID)
        let firstMessageID = try #require(first.gmailMessageID)

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")

        #expect(await h.write.gmail.callLog == [.listHistory])
        #expect(await h.write.gmail.callCount(.getMessage) == 0)
        #expect(await h.write.gmail.callCount(.listDrafts) == 0)
        #expect(await h.write.gmail.callCount(.getDraft) == 0)
        #expect(await h.write.gmail.unitsUsed == QuotaCost.units(.listHistory))

        let storedFirst = try #require(try h.write.store.message(account: h.write.account, gmailMessageID: firstMessageID))
        #expect(storedFirst.isDraft && storedFirst.subject == "Quarterly plan")
        #expect(try h.write.store.body(storedFirst.id)?.html == "<p>First draft.</p>")
        #expect(await h.syncer.draftCache[gmailDraftID.rawValue]?.gmailMessageID == firstMessageID)
        let draftsPage = try h.write.store.threadPage(view: .system(h.write.account, .drafts), after: nil, limit: 20)
        #expect(draftsPage.items.count == 1)

        var updatedContent = first.content
        updatedContent.bodyHTML = "<p>Second autosave.</p>"
        _ = try h.write.store.updateDraft(draftID, content: updatedContent, expectedVersion: first.localVersion)
        let second = try await h.write.upload(draftID, drainer: h.drainer)
        let secondMessageID = try #require(second.gmailMessageID)
        #expect(second.gmailDraftID == gmailDraftID && secondMessageID != firstMessageID)

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")

        #expect(await h.write.gmail.callLog == [.listHistory])
        #expect(await h.write.gmail.callCount(.getMessage) == 0)
        #expect(await h.write.gmail.callCount(.listDrafts) == 0)
        #expect(await h.write.gmail.callCount(.getDraft) == 0)
        #expect(try h.write.store.message(account: h.write.account, gmailMessageID: firstMessageID) == nil)
        let storedSecond = try #require(try h.write.store.message(account: h.write.account, gmailMessageID: secondMessageID))
        #expect(storedSecond.isDraft)
        #expect(try h.write.store.body(storedSecond.id)?.html == "<p>Second autosave.</p>")
        #expect(await h.syncer.draftCache[gmailDraftID.rawValue]?.gmailMessageID == secondMessageID)
    }

    @Test func twoAutosavesBeforeOneSyncAndMultiPageHistorySkipEchoFetches() async throws {
        let h = try await EchoHarness(settings: SyncSettings(historyPageSize: 1))
        let draftID = try h.write.newDraft(subject: "Multi-save", html: "<p>v1</p>")
        let v1 = try await h.write.upload(draftID, drainer: h.drainer)
        var content = v1.content
        content.bodyHTML = "<p>v2</p>"
        _ = try h.write.store.updateDraft(draftID, content: content, expectedVersion: v1.localVersion)
        let v2 = try await h.write.upload(draftID, drainer: h.drainer)
        let v1Message = try #require(v1.gmailMessageID)
        let v2Message = try #require(v2.gmailMessageID)

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")

        #expect(await h.write.gmail.callCount(.getMessage) == 0)
        #expect(await h.write.gmail.callCount(.listDrafts) == 0)
        #expect(await h.write.gmail.callCount(.getDraft) == 0)
        #expect(try h.write.store.message(account: h.write.account, gmailMessageID: v1Message) == nil)
        #expect(try h.write.store.message(account: h.write.account, gmailMessageID: v2Message)?.isDraft == true)
    }

    @Test func scheduledDraftUploadSeedsDraftCacheForPreflightConfirmationWithoutEchoFetch() async throws {
        let h = try await EchoHarness(clock: sendClock())
        let sendAt = h.write.clock.now.addingTimeInterval(600)
        let draftID = try h.write.newDraft(subject: "Scheduled note", html: "<p>Send later.</p>")
        try h.write.store.scheduleSend(draftID, at: sendAt)
        await h.drainer.drainOnce()
        let uploaded = try h.write.draft(draftID)
        let gmailDraftID = try #require(uploaded.gmailDraftID)
        let gmailMessageID = try #require(uploaded.gmailMessageID)

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")

        #expect(await h.write.gmail.callCount(.getMessage) == 0)
        #expect(await h.write.gmail.callCount(.listDrafts) == 0)
        #expect(await h.write.gmail.callCount(.getDraft) == 0)
        #expect(await h.syncer.draftCache[gmailDraftID.rawValue]?.gmailMessageID == gmailMessageID)

        let context = RunnerContext(account: h.write.account, store: h.write.store, syncer: h.syncer, api: h.write.gmail,
                                    clock: h.write.clock, jitter: .zero, emit: { _ in }, pokeDrainer: {},
                                    isReachable: { true }, labelsFreshness: LabelsFreshness())
        let check = try await ScheduleGuard(context).confirmScheduledSend(uploaded)
        #expect(check == .proceed)
        #expect(await h.write.gmail.callCount(.listDrafts) == 0)
    }

    @Test func externalEditAfterAutosaveStillFetchesAndUpdatesLocalDraft() async throws {
        let h = try await EchoHarness()
        let draftID = try h.write.newDraft(subject: "Shared draft", html: "<p>Local version.</p>")
        let uploaded = try await h.write.upload(draftID, drainer: h.drainer)
        let gmailDraftID = try #require(uploaded.gmailDraftID)

        try await h.syncer.sync(reason: "poll")
        let updated = try await h.write.gmail.updateDraft(
            id: gmailDraftID.rawValue,
            rawRFC822: rawDraft(subject: "Shared draft", body: "Edited on web.", headers: [:]),
            threadID: nil)
        let externalMessageID = try #require(updated.message?.id)

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")

        #expect(await h.write.gmail.callCount(.getMessage) == 1)
        #expect(await h.write.gmail.callCount(.listDrafts) == 1)
        #expect(await h.write.gmail.callCount(.getDraft) == 1)
        let after = try h.write.draft(draftID)
        #expect(after.gmailMessageID?.rawValue == externalMessageID)
        #expect(((after.content.bodyText ?? "") + after.content.bodyHTML).contains("Edited on web."))
        #expect(after.localVersion == uploaded.localVersion + 1 && !after.isDirty)
    }

    @Test func externalDraftAlongsideOurAutosaveSkipsEchoAndFetchesOnlyExternalDraft() async throws {
        let h = try await EchoHarness()
        let mine = try h.write.newDraft(subject: "Mine", html: "<p>Own autosave.</p>")
        let uploaded = try await h.write.upload(mine, drainer: h.drainer)
        let external = try await h.write.gmail.createDraft(
            rawRFC822: rawDraft(subject: "Created elsewhere", body: "Remote draft.", headers: [:]),
            threadID: nil)

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")

        #expect(await h.write.gmail.callCount(.getMessage) == 1)
        #expect(await h.write.gmail.callCount(.listDrafts) == 1)
        #expect(await h.write.gmail.callCount(.getDraft) == 1)
        let fetchedExternal = try h.write.store.draft(account: h.write.account,
                                                      gmailDraftID: GmailDraftID(external.id))
        #expect(fetchedExternal?.content.subject == "Created elsewhere")
        let myMessage = try #require(uploaded.gmailMessageID)
        #expect(try h.write.store.message(account: h.write.account, gmailMessageID: myMessage)?.isDraft == true)
    }

    @Test func externalDeletionOfUploadedDraftStillRefreshesAndDiscardsLocalDraft() async throws {
        let h = try await EchoHarness()
        let draftID = try h.write.newDraft(subject: "Deleted elsewhere", html: "<p>Body.</p>")
        let uploaded = try await h.write.upload(draftID, drainer: h.drainer)
        let gmailDraftID = try #require(uploaded.gmailDraftID)

        try await h.write.gmail.deleteDraft(id: gmailDraftID.rawValue)

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")

        #expect(await h.write.gmail.callCount(.listDrafts) == 1)
        #expect(try h.write.draft(draftID).state == .discarded)
    }

    @Test func externalLabelChangeOnUploadedDraftStillTriggersRefreshAndAppliesDelta() async throws {
        let h = try await EchoHarness()
        let draftID = try h.write.newDraft(subject: "Labelled elsewhere", html: "<p>Body.</p>")
        let uploaded = try await h.write.upload(draftID, drainer: h.drainer)
        let messageID = try #require(uploaded.gmailMessageID)
        let label = await h.write.gmail.addUserLabel("FollowUp")
        await h.write.gmail.modifyLabels(messageID: messageID.rawValue, add: [label])

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")

        #expect(await h.write.gmail.callCount(.listDrafts) == 1)
        #expect(await h.write.gmail.callCount(.getMessage) == 0)
        let stored = try #require(try h.write.store.message(account: h.write.account, gmailMessageID: messageID))
        #expect(stored.labelIDs.contains(GmailLabelID(label)))
    }

    @Test func localDiscardAndLocalSendSkipRedundantDraftRefreshOnNextSync() async throws {
        let h = try await EchoHarness(clock: sendClock())
        let toDiscard = try h.write.newDraft(subject: "To discard", html: "<p>Drop me.</p>")
        _ = try await h.write.upload(toDiscard, drainer: h.drainer)
        try await h.syncer.sync(reason: "poll")

        _ = try h.write.store.discardDraft(toDiscard)
        await h.drainer.drainOnce()
        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await h.write.gmail.callLog == [.listHistory])
        #expect(await h.write.gmail.callCount(.listDrafts) == 0)

        let toSend = try h.write.newDraft(subject: "To send", html: "<p>Ship it.</p>")
        _ = try await h.write.upload(toSend, drainer: h.drainer)
        try await h.syncer.sync(reason: "poll")
        let receipt = try h.write.store.send(toSend, undoWindow: .zero, origin: .app)
        h.write.advancePast(receipt)
        await h.drainer.drainOnce()
        #expect(try h.write.draft(toSend).state == .sent)

        await h.write.gmail.resetAccounting()
        try await h.syncer.sync(reason: "poll")
        #expect(await h.write.gmail.callCount(.listDrafts) == 0)
        #expect(await h.write.gmail.callCount(.getDraft) == 0)
        #expect(await h.write.gmail.callCount(.getMessage) == 0)
    }

    @Test func directRefreshDraftsReusesEchoCacheAndFullResyncClearsIt() async throws {
        let h = try await EchoHarness()
        let draftID = try h.write.newDraft(subject: "Direct refresh", html: "<p>Hello.</p>")
        let uploaded = try await h.write.upload(draftID, drainer: h.drainer)
        let messageID = try #require(uploaded.gmailMessageID)

        await h.write.gmail.resetAccounting()
        try await h.syncer.refreshDrafts()
        #expect(await h.write.gmail.callCount(.listDrafts) == 1)
        #expect(await h.write.gmail.callCount(.getDraft) == 0)
        #expect(try h.write.store.message(account: h.write.account, gmailMessageID: messageID)?.isDraft == true)

        await h.write.gmail.expireAllHistory()
        try await h.syncer.sync(reason: "poll")
        await h.write.gmail.resetAccounting()
        try await h.syncer.refreshDrafts()
        #expect(await h.write.gmail.callCount(.getDraft) == 1, "full resync clears echo and draft caches")
    }

    @Test func schedulePreflightSharesLabelFreshnessWithAccountSyncer() async throws {
        let clock = TestClock(now: testNow)
        let h = try await EchoHarness(clock: clock)
        try await h.syncer.refreshLabels()
        await h.write.gmail.resetAccounting()

        let context = RunnerContext(account: h.write.account, store: h.write.store, syncer: h.syncer, api: h.write.gmail,
                                    clock: clock, jitter: .zero, emit: { _ in }, pokeDrainer: {},
                                    isReachable: { true }, labelsFreshness: LabelsFreshness())
        let guardCheck = ScheduleGuard(context)
        #expect(await guardCheck.historyCheck())
        #expect(await h.write.gmail.callCount(.listLabels) == 0)

        clock.advance(by: ScheduleGuard.labelsMaxAge)
        #expect(await guardCheck.historyCheck())
        #expect(await h.write.gmail.callCount(.listLabels) == 1)
    }

    @Test func activationWhileOfflineSkipsLabelRefresh() async throws {
        let h = try await EngineHarness()
        let engine = h.engine(schedulers: [])
        await engine.start()
        try await h.waitForSyncs(engine)
        let base = await h.gmail.callCount(.listLabels)
        try #require(base > 0)

        await engine.handle(.networkReachable(false))
        h.clock.advance(by: .seconds(601))
        await engine.handle(.didBecomeActive)

        #expect(await engine.activationLabelRefreshes.isEmpty)
        #expect(await h.gmail.callCount(.listLabels) == base)
        await engine.stop()
    }
}
