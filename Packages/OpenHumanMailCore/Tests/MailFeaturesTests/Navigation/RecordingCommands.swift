import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Synchronization

final class RecordingCommands: MailCommanding {
    let store: FakeMailStore
    private let log = Mutex<[String]>([])
    private let scheduleHold = Mutex<Checkpoint?>(nil)
    private let createHold = Mutex<Checkpoint?>(nil)
    private let sendHold = Mutex<Checkpoint?>(nil)
    private let sendHook = Mutex<(@Sendable (DraftKey) async -> Void)?>(nil)
    private let sendStartHook = Mutex<(@Sendable (DraftKey) async -> Void)?>(nil)
    private let cancelScheduleHook = Mutex<(@Sendable () async -> Void)?>(nil)
    private let cancelSendHook = Mutex<(@Sendable (SendToken) async -> Void)?>(nil)
    private let cancelledSendHook = Mutex<(@Sendable (SendToken) async -> Void)?>(nil)
    private let discardFailure = Mutex<MailPortError?>(nil)
    private let sendFailures = Mutex<[DraftKey: MailPortError]>([:])
    private let createFailure = Mutex<MailPortError?>(nil)
    private let threadedCreateFailure = Mutex<MailPortError?>(nil)
    private let scheduleFailure = Mutex<MailPortError?>(nil)
    private let applied = Mutex<[MailCommand]>([])

    init(_ store: FakeMailStore) { self.store = store }

    var calls: [String] { log.withLock { $0 } }
    var commands: [MailCommand] { applied.withLock { $0 } }
    private func record(_ name: String) { log.withLock { $0.append(name) } }

    func holdSchedules(at checkpoint: Checkpoint) { scheduleHold.withLock { $0 = checkpoint } }
    func holdCreates(at checkpoint: Checkpoint) { createHold.withLock { $0 = checkpoint } }
    // The store has the send; the call returns once the checkpoint is released
    func holdSends(at checkpoint: Checkpoint) { sendHold.withLock { $0 = checkpoint } }
    // Runs once the store has the send, before the call returns, as a slow queue would
    func afterSending(_ body: @escaping @Sendable (DraftKey) async -> Void) { sendHook.withLock { $0 = body } }
    // Runs as a send call starts, before the store sees it or an injected failure is thrown
    func beforeSending(_ body: @escaping @Sendable (DraftKey) async -> Void) { sendStartHook.withLock { $0 = body } }
    // Runs just before the store cancels a schedule, as a scheduler pass that wins the race would
    func beforeCancellingSchedules(_ body: @escaping @Sendable () async -> Void) { cancelScheduleHook.withLock { $0 = body } }
    // Runs just before the store cancels a send, as a drainer that takes the send first would
    func beforeCancellingSends(_ body: @escaping @Sendable (SendToken) async -> Void) { cancelSendHook.withLock { $0 = body } }
    // Runs once the store has cancelled a send, before the call returns, as a busy writer would
    func afterCancellingSends(_ body: @escaping @Sendable (SendToken) async -> Void) {
        cancelledSendHook.withLock { $0 = body }
    }
    func failDiscards(with error: MailPortError) { discardFailure.withLock { $0 = error } }
    func failSend(of key: DraftKey, with error: MailPortError) { sendFailures.withLock { $0[key] = error } }
    // Every draft creation fails until cleared with nil
    func failCreates(with error: MailPortError?) { createFailure.withLock { $0 = error } }
    // Every reply and reply-all creation fails until cleared with nil, as when the message it answers is gone
    func failThreadedCreates(with error: MailPortError?) { threadedCreateFailure.withLock { $0 = error } }
    // Every schedule fails until cleared with nil
    func failSchedules(with error: MailPortError?) { scheduleFailure.withLock { $0 = error } }

    func apply(_ command: MailCommand) async throws -> UndoToken {
        record("apply")
        applied.withLock { $0.append(command) }
        return try await store.apply(command)
    }
    func undo(_ token: UndoToken) async throws -> UndoToken? { record("undo"); return try await store.undo(token) }
    func createDraft(_ input: DraftInput) async throws -> (key: DraftKey, version: Int) {
        record("createDraft")
        if let hold = createHold.withLock({ $0 }) { await hold.pass() }
        if let failure = createFailure.withLock({ $0 }) { throw failure }
        if input.mode == .reply || input.mode == .replyAll, let failure = threadedCreateFailure.withLock({ $0 }) {
            throw failure
        }
        return try await store.createDraft(input)
    }
    func updateDraft(_ key: DraftKey, _ fields: DraftFields, expectedVersion: Int?) async throws -> Int {
        record("updateDraft"); return try await store.updateDraft(key, fields, expectedVersion: expectedVersion)
    }
    func flushDraft(_ key: DraftKey) async throws { record("flushDraft"); try await store.flushDraft(key) }
    func discardDraft(_ key: DraftKey) async throws {
        record("discardDraft")
        if let failure = discardFailure.withLock({ $0 }) { throw failure }
        try await store.discardDraft(key)
    }
    func discardDrafts(in threads: [ThreadKey]) async throws {
        record("discardDrafts")
        if let failure = discardFailure.withLock({ $0 }) { throw failure }
        try await store.discardDrafts(in: threads)
    }
    func setReviewState(_ key: DraftKey, _ state: DraftReview) async throws {
        record("setReviewState"); try await store.setReviewState(key, state)
    }
    func resolveDraftConflict(_ key: DraftKey, _ resolution: DraftConflictResolution) async throws {
        record("resolveDraftConflict"); try await store.resolveDraftConflict(key, resolution)
    }
    func send(_ key: DraftKey, undoWindow: Duration) async throws -> SendToken {
        record("send")
        if let hook = sendStartHook.withLock({ $0 }) { await hook(key) }
        if let failure = sendFailures.withLock({ $0.removeValue(forKey: key) }) { throw failure }
        let token = try await store.send(key, undoWindow: undoWindow)
        if let hook = sendHook.withLock({ $0 }) { await hook(key) }
        if let hold = sendHold.withLock({ $0 }) { await hold.pass() }
        return token
    }
    func cancelSend(_ token: SendToken) async throws -> Bool {
        record("cancelSend")
        if let hook = cancelSendHook.withLock({ $0 }) { await hook(token) }
        let cancelled = try await store.cancelSend(token)
        if let hook = cancelledSendHook.withLock({ $0 }) { await hook(token) }
        return cancelled
    }
    func sendNow(_ token: SendToken) async throws -> Bool { record("sendNow"); return try await store.sendNow(token) }
    func scheduleSend(_ key: DraftKey, at: Date) async throws {
        record("scheduleSend")
        if let hold = scheduleHold.withLock({ $0 }) { await hold.pass() }
        if let failure = scheduleFailure.withLock({ $0 }) { throw failure }
        try await store.scheduleSend(key, at: at)
    }
    func scheduleSend(_ key: DraftKey, at: Date, condition: SendLaterCondition) async throws {
        record("scheduleSend:\(condition.rawValue)")
        if let failure = scheduleFailure.withLock({ $0 }) { throw failure }
        try await store.scheduleSend(key, at: at, condition: condition)
    }
    func cancelScheduledSend(_ key: DraftKey) async throws {
        record("cancelScheduledSend")
        if let hook = cancelScheduleHook.withLock({ $0 }) { await hook() }
        try await store.cancelScheduledSend(key)
    }
    func draftRemoteAttachments(_ key: DraftKey) async throws -> [RemoteDraftAttachment] {
        try await store.draftRemoteAttachments(key)
    }
    func fetchDraftNow(_ account: AccountID, gmailDraftID: GmailDraftID) async throws -> DraftKey? {
        record("fetchDraftNow"); return try await store.fetchDraftNow(account, gmailDraftID: gmailDraftID)
    }
    func fetchThreadNow(_ account: AccountID, gmailThreadID: GmailThreadID) async throws -> ThreadKey? {
        record("fetchThreadNow"); return try await store.fetchThreadNow(account, gmailThreadID: gmailThreadID)
    }
    func createLabel(_ account: AccountID, name: String, applyTo: [ThreadKey]) async throws -> UndoToken {
        record("createLabel"); return try await store.createLabel(account, name: name, applyTo: applyTo)
    }
    func renameLabel(_ account: AccountID, labelID: GmailLabelID, to name: String) async throws -> LabelEditResult {
        record("renameLabel"); return try await store.renameLabel(account, labelID: labelID, to: name)
    }
    func deleteLabel(_ account: AccountID, labelID: GmailLabelID) async throws -> LabelEditResult {
        record("deleteLabel"); return try await store.deleteLabel(account, labelID: labelID)
    }
    func upsertSnippet(_ snippet: SnippetInfo) async throws -> SnippetInfo {
        record("upsertSnippet"); return try await store.upsertSnippet(snippet)
    }
    func deleteSnippet(_ id: SnippetInfo.ID) async throws { record("deleteSnippet"); try await store.deleteSnippet(id) }
    func recordSnippetUse(_ id: SnippetInfo.ID) async throws { record("recordSnippetUse"); try await store.recordSnippetUse(id) }
    func storeSnippetAttachment(_ file: URL, mimeType: String) async throws -> SnippetAttachmentInfo {
        record("storeSnippetAttachment"); return try await store.storeSnippetAttachment(file, mimeType: mimeType)
    }
    func storeSnippetAttachment(data: Data, filename: String, mimeType: String) async throws -> SnippetAttachmentInfo {
        record("storeSnippetAttachment"); return try await store.storeSnippetAttachment(data: data, filename: filename, mimeType: mimeType)
    }
    func unsubscribe(_ key: MessageKey) async throws { record("unsubscribe"); try await store.unsubscribe(key) }
    func upsertSplit(_ split: SplitDefinition) async throws -> SplitKey { record("upsertSplit"); return try await store.upsertSplit(split) }
    func deleteSplit(_ account: AccountID, _ key: SplitKey) async throws { record("deleteSplit"); try await store.deleteSplit(account, key) }
    func reorderSplits(_ account: AccountID, _ order: [SplitKey]) async throws {
        record("reorderSplits"); try await store.reorderSplits(account, order)
    }
    func dismissFailedOperation(_ id: FailedOperationInfo.ID) async throws {
        record("dismissFailedOperation"); try await store.dismissFailedOperation(id)
    }
}
