import Foundation
import MailFakes
import MailModel
import MailRender
import OpenHumanCore
import Synchronization
import Testing
@testable import MailFeatures

@MainActor
@Suite struct ComposeSaveConflictTests {
    @Test func aSecondConflictKeepsTheTypedTextAndOffersTheChoice() async throws {
        let h = SaveHarness()
        let session = try h.session(try await h.account())
        let key = try await h.savedDraft(session, text: "First")
        let before = h.commands.updateCount
        h.commands.moveStoredVersion(times: 2) { n in SaveHarness.fields("Edited elsewhere \(n)") }

        session.updateBody(doc("Typed here"))
        await soon { h.commands.updateCount == before + 3 && session.saveState == .saved }
        #expect(session.plainText == "Typed here", "two conflicts in a row never reload over the typing")
        #expect(session.notice == nil && session.offersConflictChoice, "the other version is offered")
        let row = try #require(await h.row(key))
        #expect(row.fields.bodyHTML.contains("Typed here") && session.version == row.version)
    }

    @Test func aDraftThatKeepsChangingKeepsTheTextUnsavedUntilItIsChosen() async throws {
        let h = SaveHarness()
        let session = try h.session(try await h.account())
        let key = try await h.savedDraft(session, text: "First")
        let before = h.commands.updateCount
        h.commands.moveStoredVersion(times: 10) { n in SaveHarness.fields("Edited elsewhere \(n)") }

        session.updateBody(doc("Typed here"))
        await soon { if case .failed = session.saveState { true } else { false } }
        #expect(h.commands.updateCount == before + 1 + ComposeSession.conflictRetries)
        #expect(session.plainText == "Typed here" && session.offersConflictChoice)
        #expect(session.notice?.kind == .warning)
        #expect(try #require(await h.row(key)).fields.bodyHTML.contains("Edited elsewhere"))
        let kept = try #require(h.recovery.saved.last)
        #expect(kept.document == doc("Typed here") && kept.version == session.version, "a crash now still keeps the typing")

        h.commands.moveStoredVersion(times: 0) { _ in SaveHarness.fields("") }
        await session.keepMine()
        #expect(session.saveState == .saved && !session.offersConflictChoice)
        #expect(try #require(await h.row(key)).fields.bodyHTML.contains("Typed here"))
    }

    @Test func aScheduledSendThatGoesOutWhileTypingKeepsTheChangesAsANewDraft() async throws {
        let h = SaveHarness()
        let session = try h.session(try await h.account())
        let key = try await h.savedDraft(session, text: "Planned words")
        try await h.store.scheduleSend(key, at: fixedNow.addingTimeInterval(60))
        await soon { session.sendAt != nil }
        #expect(h.openDrafts.isOpen(key), "a scheduled draft open in a composer is marked open")

        // The scheduler sends what is stored, then the typing that came after it reaches the composer
        _ = try await h.store.send(key, undoWindow: .zero)
        session.updateBody(doc("Second thoughts"))
        await soon { session.draftKey != nil && session.draftKey != key && session.saveState == .saved }
        h.store.completeHeldSends()

        let fresh = try #require(session.draftKey)
        let row = try #require(await h.row(fresh))
        #expect(row.fields.bodyHTML.contains("Second thoughts") && row.status == .editing && row.sendAt == nil)
        #expect(session.plainText == "Second thoughts" && session.sendAt == nil && session.isOpen)
        #expect(session.notice?.text.hasPrefix("This message went out before your latest changes") == true)
        await soon { h.store.sentMessages.count == 1 }
        #expect(h.store.sentMessages.first?.bodyHTML.contains("Planned words") == true)
        #expect(h.wentAway.isEmpty, "the composer is not closed as sent")
        #expect(h.openDrafts.isOpen(fresh) && !h.openDrafts.isOpen(key))
    }

    @Test func typingSavedAfterTheDraftWasSentBecomesANewDraft() async throws {
        let h = SaveHarness()
        let session = try h.session(try await h.account())
        let key = try await h.savedDraft(session, text: "Planned words")
        session.stopObserving()
        _ = try await h.store.send(key, undoWindow: .zero)
        h.store.completeHeldSends()
        #expect(await h.row(key) == nil)

        session.updateBody(doc("Second thoughts"))
        await soon { session.draftKey != nil && session.draftKey != key && session.saveState == .saved }
        let fresh = try #require(session.draftKey)
        #expect(try #require(await h.row(fresh)).fields.bodyHTML.contains("Second thoughts"))
        #expect(session.plainText == "Second thoughts" && session.notice?.kind == .info)
    }

    @Test func aCleanComposerClosesWhenItsScheduledDraftGoesOut() async throws {
        let h = SaveHarness()
        let session = try h.session(try await h.account())
        let key = try await h.savedDraft(session, text: "Planned words")
        try await h.store.scheduleSend(key, at: fixedNow.addingTimeInterval(60))
        await soon { session.sendAt != nil }
        let creates = h.commands.createCount

        _ = try await h.store.send(key, undoWindow: .zero)
        h.store.completeHeldSends()
        await soon { h.wentAway.count == 1 }
        #expect(session.draftKey == key && h.commands.createCount == creates, "nothing new is made from unchanged text")
    }

    @Test func theOpenMarkFollowsTheComposer() async throws {
        let h = SaveHarness()
        let session = try h.session(try await h.account())
        let key = try await h.savedDraft(session, text: "Planned words")
        let closes = h.openDrafts.closes()
        #expect(h.openDrafts.isOpen(key))
        session.expectsDraftGone = true
        #expect(!h.openDrafts.isOpen(key), "a draft this window is sending is not held back")
        session.expectsDraftGone = false
        #expect(h.openDrafts.isOpen(key))
        session.isOpen = false
        #expect(!h.openDrafts.isOpen(key), "a closed or hidden composer lets go")
        for await closed in closes {
            #expect(closed == key)
            break
        }
        session.isOpen = true
        #expect(h.openDrafts.isOpen(key))
    }

    @Test func aRecoveredBodyThatDiffersFromTheStoredRowIsUnsaved() async throws {
        let h = SaveHarness()
        let account = try await h.account()
        let first = try h.session(account)
        let key = try await h.savedDraft(first, text: "Saved text")
        let matching = try #require(h.recovery.saved.last)
        first.stopObserving()
        let row = try #require(await h.row(key))

        let reopened = try h.session(account)
        reopened.load(from: row, recovered: matching)
        let before = h.commands.updateCount
        #expect(await reopened.save())
        #expect(h.commands.updateCount == before, "a record that matches the row writes nothing")

        let ahead = DraftRecoveryRecord(draftID: key.rawValue, version: row.version,
                                        document: doc("Saved text and the words typed before the crash"),
                                        quotedText: "", includeSignature: matching.includeSignature)
        let restored = try h.session(account)
        restored.load(from: row, recovered: ahead)
        #expect(restored.plainText == "Saved text and the words typed before the crash")
        #expect(await restored.save())
        #expect(h.commands.updateCount == before + 1)
        #expect(try #require(await h.row(key)).fields.bodyHTML.contains("typed before the crash"),
                "what is shown is what a send would write")
    }

    @Test func theRecoveryRecordHoldsWhatTheSaveStored() async throws {
        let h = SaveHarness()
        let session = try h.session(try await h.account())
        _ = try await h.savedDraft(session, text: "First")
        let stored = try #require(session.version)
        h.commands.beforeNextUpdate {
            await MainActor.run { session.updateBody(doc("Typed during the save")) }
        }

        session.updateBody(doc("Before the save"))
        await soon { session.version == stored + 2 && session.saveState == .saved }
        let records = h.recovery.saved
        #expect(records.first(where: { $0.version == stored + 1 })?.document == doc("Before the save"))
        #expect(records.first(where: { $0.version == stored + 2 })?.document == doc("Typed during the save"))
    }

    @Test func fileRecoveryWritesInTheBackgroundAndLoadsInOrder() throws {
        let dir = TemporaryDirectory("oh-recovery-order", isDirectory: true)
        let writer = FileDraftRecovery(directory: dir.url)
        let reader = FileDraftRecovery(directory: dir.url)
        let key = DraftKey("00000000-0000-4000-8000-000000000042")
        let record = DraftRecoveryRecord(draftID: key.rawValue, version: 3, document: doc("Saved"), quotedText: "",
                                         includeSignature: true)
        writer.save(record)
        #expect(reader.load(key, version: 3) == record, "a load waits for the save before it")
        writer.remove(key)
        #expect(reader.load(key, version: 3) == nil)
        writer.save(record)
        writer.waitForPendingWrites()
        let file = try #require(writer.url(key.rawValue))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func removingARecoveryRecordClearsTheFolderAWriteRecreated() throws {
        let dir = TemporaryDirectory("oh-recovery-remove", isDirectory: true)
        let recovery = FileDraftRecovery(directory: dir.url)
        let key = DraftKey("00000000-0000-4000-8000-000000000043")
        let folder = dir.url.appendingPathComponent(key.rawValue, isDirectory: true)
        recovery.save(DraftRecoveryRecord(draftID: key.rawValue, version: 1, document: doc("Saved"), quotedText: "",
                                          includeSignature: true))
        recovery.remove(key)
        recovery.waitForPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: folder.path), "an empty folder goes with the record")

        recovery.save(DraftRecoveryRecord(draftID: key.rawValue, version: 2, document: doc("Saved"), quotedText: "",
                                          includeSignature: true))
        recovery.waitForPendingWrites()
        let staged = folder.appendingPathComponent("notes.txt")
        try Data("synthetic".utf8).write(to: staged)
        recovery.remove(key)
        recovery.waitForPendingWrites()
        #expect(FileManager.default.fileExists(atPath: staged.path), "a staged attachment stays")
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("draft.json").path))
    }
}

@MainActor
private final class SaveHarness {
    let store = FakeMailStore(corpus: .make(threadCount: 3, now: fixedNow),
                              options: .init(remoteAck: .immediate, heldSends: .manual, now: { fixedNow }))
    let commands: HookedCommands
    let openDrafts = OpenDraftRegistry()
    let recovery = RecordingRecovery()
    let staging = TemporaryDirectory("oh-save-conflict", isDirectory: true)
    private(set) var wentAway: [DraftStatus] = []

    init() { commands = HookedCommands(store) }

    nonisolated static func fields(_ text: String) -> DraftFields {
        DraftFields(from: EmailAddress(email: "robin@example.com"), to: [EmailAddress(email: "dana@acme.example")],
                    subject: "Plan", bodyHTML: "<div dir=\"auto\"><p>\(text)</p></div>")
    }

    func account() async throws -> Account {
        try #require(await ComposeManager.first(store.accounts())?.first)
    }

    func session(_ account: Account) throws -> ComposeSession {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let services = ComposeServices(
            data: store, commands: commands,
            timing: ComposeTiming(autosaveDelay: .milliseconds(1), now: { fixedNow }, sleep: { _ in }),
            recovery: recovery, staging: DirectoryAttachmentStaging(directory: staging.url), calendar: calendar,
            locale: Locale(identifier: "en_US_POSIX"), accountCount: { 1 }, location: { nil }, canUndo: { false },
            canRedo: { false }, defaultFromSetting: { _ in nil }, rememberFrom: { _, _ in }, recordSnippetUse: { _ in },
            draftOpened: { _ in }, openDrafts: openDrafts)
        let session = ComposeSession(account: account, mode: .new, thread: nil, placement: .modal,
                                     from: FromResolver.forNew(account: account, defaultSetting: nil), services: services)
        session.onDraftGone = { [weak self] _, status in self?.wentAway.append(status) }
        return session
    }

    func savedDraft(_ session: ComposeSession, text: String) async throws -> DraftKey {
        session.to.text = "dana@acme.example,"
        session.updateBody(doc(text))
        await soon { session.draftKey != nil && session.saveState == .saved }
        await session.settle()
        return try #require(session.draftKey)
    }

    func row(_ key: DraftKey) async -> DraftSummary? {
        do { for try await row in store.draft(key) { return row } } catch {}
        return nil
    }
}

private final class RecordingRecovery: DraftRecoveryStoring {
    private let inner = InMemoryDraftRecovery()
    private let records = Mutex<[DraftRecoveryRecord]>([])

    var saved: [DraftRecoveryRecord] { records.withLock { $0 } }

    func save(_ record: DraftRecoveryRecord) {
        records.withLock { $0.append(record) }
        inner.save(record)
    }

    func load(_ draft: DraftKey, version: Int) -> DraftRecoveryRecord? { inner.load(draft, version: version) }
    func remove(_ draft: DraftKey) { inner.remove(draft) }
}

/// The fake store's commands, with a hook that runs before each draft update.
private final class HookedCommands: MailCommanding {
    typealias Hook = @Sendable (DraftKey) async -> Void
    let store: FakeMailStore
    private let hooks = Mutex<[SendableBox<Hook>]>([])
    private let movesLeft = Mutex<(count: Int, made: Int, fields: SendableBox<@Sendable (Int) -> DraftFields>?)>((0, 0, nil))
    private let updates = Mutex(0)
    private let creates = Mutex(0)

    init(_ store: FakeMailStore) { self.store = store }

    var updateCount: Int { updates.withLock { $0 } }
    var createCount: Int { creates.withLock { $0 } }

    /// The next `times` updates each find the stored draft changed by someone else first.
    func moveStoredVersion(times: Int, to fields: @escaping @Sendable (Int) -> DraftFields) {
        movesLeft.withLock { $0 = (times, 0, SendableBox(fields)) }
    }

    func beforeNextUpdate(_ hook: @escaping @Sendable () async -> Void) {
        let wrapped: Hook = { @Sendable _ in await hook() }
        hooks.withLock { $0.append(SendableBox(wrapped)) }
    }

    func updateDraft(_ key: DraftKey, _ fields: DraftFields, expectedVersion: Int?) async throws -> Int {
        updates.withLock { $0 += 1 }
        let hook = hooks.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        await hook?.value(key)
        let theirs = movesLeft.withLock { m -> DraftFields? in
            guard m.count > 0, let make = m.fields else { return nil }
            m.count -= 1
            m.made += 1
            return make.value(m.made)
        }
        if let theirs { _ = try await store.updateDraft(key, theirs, expectedVersion: nil) }
        return try await store.updateDraft(key, fields, expectedVersion: expectedVersion)
    }

    func createDraft(_ input: DraftInput) async throws -> (key: DraftKey, version: Int) {
        creates.withLock { $0 += 1 }
        return try await store.createDraft(input)
    }

    func undo(_ token: UndoToken) async throws -> UndoToken? { try await store.undo(token) }
    func apply(_ command: MailCommand) async throws -> UndoToken { try await store.apply(command) }
    func flushDraft(_ key: DraftKey) async throws { try await store.flushDraft(key) }
    func discardDraft(_ key: DraftKey) async throws { try await store.discardDraft(key) }
    func discardDrafts(in threads: [ThreadKey]) async throws { try await store.discardDrafts(in: threads) }
    func setReviewState(_ key: DraftKey, _ state: DraftReview) async throws { try await store.setReviewState(key, state) }
    func resolveDraftConflict(_ key: DraftKey, _ resolution: DraftConflictResolution) async throws {
        try await store.resolveDraftConflict(key, resolution)
    }
    func send(_ key: DraftKey, undoWindow: Duration) async throws -> SendToken {
        try await store.send(key, undoWindow: undoWindow)
    }
    func cancelSend(_ token: SendToken) async throws -> Bool { try await store.cancelSend(token) }
    func sendNow(_ token: SendToken) async throws -> Bool { try await store.sendNow(token) }
    func scheduleSend(_ key: DraftKey, at: Date) async throws { try await store.scheduleSend(key, at: at) }
    func scheduleSend(_ key: DraftKey, at: Date, condition: SendLaterCondition) async throws {
        try await store.scheduleSend(key, at: at, condition: condition)
    }
    func cancelScheduledSend(_ key: DraftKey) async throws { try await store.cancelScheduledSend(key) }
    func fetchDraftNow(_ account: AccountID, gmailDraftID: GmailDraftID) async throws -> DraftKey? {
        try await store.fetchDraftNow(account, gmailDraftID: gmailDraftID)
    }
    func fetchThreadNow(_ account: AccountID, gmailThreadID: GmailThreadID) async throws -> ThreadKey? {
        try await store.fetchThreadNow(account, gmailThreadID: gmailThreadID)
    }
    func createLabel(_ account: AccountID, name: String, applyTo: [ThreadKey]) async throws -> UndoToken {
        try await store.createLabel(account, name: name, applyTo: applyTo)
    }
    func upsertSnippet(_ snippet: SnippetInfo) async throws -> SnippetInfo { try await store.upsertSnippet(snippet) }
    func deleteSnippet(_ id: SnippetInfo.ID) async throws { try await store.deleteSnippet(id) }
    func recordSnippetUse(_ id: SnippetInfo.ID) async throws { try await store.recordSnippetUse(id) }
    func unsubscribe(_ key: MessageKey) async throws { try await store.unsubscribe(key) }
    func upsertSplit(_ split: SplitDefinition) async throws -> SplitKey { try await store.upsertSplit(split) }
    func deleteSplit(_ account: AccountID, _ key: SplitKey) async throws { try await store.deleteSplit(account, key) }
    func reorderSplits(_ account: AccountID, _ order: [SplitKey]) async throws { try await store.reorderSplits(account, order) }
    func dismissFailedOperation(_ id: FailedOperationInfo.ID) async throws { try await store.dismissFailedOperation(id) }
}
