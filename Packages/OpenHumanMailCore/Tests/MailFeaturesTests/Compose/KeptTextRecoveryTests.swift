import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Synchronization
import Testing
@testable import MailFeatures

// Text kept as a new draft that never reached a draft row is stored at the next launch: only in the account it was
// written in, outside its conversation when the message it answered is gone, and with one notice saying what became
// of it. Records here are synthetic.
@MainActor
@Suite(.serialized) struct KeptTextRecoveryTests {
    static let pdf = Data("%PDF-1.4 synthetic recovered attachment".utf8)
    static let goneMessage = GmailMessageID("synthetic-gone-message-1")

    private func record(_ folder: String, account: AccountID = ComposeFixture.work, email: String?,
                        mode: DraftMode = .new, replyTo gmail: GmailMessageID? = nil, body: String,
                        attachments: [DraftAttachmentInfo] = []) -> DraftRecoveryRecord {
        let fields = DraftFields(to: [EmailAddress(name: "Bob", email: "bob@example.com")], subject: "Kept",
                                 bodyHTML: "<p>\(body)</p>", attachments: attachments)
        let kept = KeptDraftText(account: account, accountEmail: email, mode: mode, replyTo: nil,
                                 replyToGmailMessageID: gmail, fields: fields)
        return DraftRecoveryRecord(draftID: folder, version: 0, document: doc(body), quotedText: "",
                                   includeSignature: false, kept: kept)
    }

    private func workEmail(_ f: ComposeFixture) async throws -> String {
        await f.loaded()
        return try #require(f.router.accounts.first { $0.id == ComposeFixture.work }?.account.email)
    }

    private func rows(_ f: ComposeFixture, containing text: String) async throws -> [DraftSummary] {
        for try await list in f.store.drafts(ComposeFixture.work, review: false) {
            return list.filter { $0.fields.bodyHTML.contains(text) }
        }
        return []
    }

    @Test func keptTextIsNeverStoredInAnotherAccountThatGotItsID() async throws {
        let f = ComposeFixture()
        _ = try await workEmail(f)
        let recovery = InMemoryDraftRecovery()
        f.compose.recovery = recovery
        // The account it was written in was removed, and a different account was given the same id
        recovery.save(record("6F1D2C3B-0000-4000-8000-00000000B001", email: "left@example.com", body: "Kept-B001"))
        // A record that holds no address never matches
        recovery.save(record("6F1D2C3B-0000-4000-8000-00000000B002", email: nil, body: "Kept-B002"))
        // No account has this id any more
        recovery.save(record("6F1D2C3B-0000-4000-8000-00000000B003", account: AccountID(99),
                             email: "gone@example.com", body: "Kept-B003"))

        let recovering = try #require(f.compose.recoverKeptText())
        await recovering.value

        #expect(!f.recorder.calls.contains("createDraft"), "nothing is stored in the account that has the id now")
        #expect(recovery.keptRecords().isEmpty, "they are not tried again at every launch")
        let stored = try await rows(f, containing: "Kept-B00")
        #expect(stored.isEmpty)
        await f.posted("3 unsent texts from accounts that are no longer in Mail weren't saved.")
    }

    @Test func aKeptReplyWhoseMessageIsGoneIsStoredOutsideTheConversation() async throws {
        let f = ComposeFixture()
        let email = try await workEmail(f)
        let recovery = InMemoryDraftRecovery()
        f.compose.recovery = recovery
        f.recorder.failThreadedCreates(with: .notFound("the draft"))
        // The address matches whatever its case
        recovery.save(record("6F1D2C3B-0000-4000-8000-00000000B004", email: email.uppercased(), mode: .reply,
                             replyTo: Self.goneMessage, body: "Kept-B004"))

        let recovering = try #require(f.compose.recoverKeptText())
        await recovering.value

        let stored = try await rows(f, containing: "Kept-B004")
        #expect(stored.count == 1)
        let row = try #require(stored.first)
        #expect(row.mode == .new)
        #expect(row.thread == nil)
        #expect(row.replyToGmailMessageID == nil)
        let creates = f.recorder.calls.filter { $0 == "createDraft" }
        #expect(creates.count == 2, "tried in its conversation first")
        #expect(recovery.keptRecords().isEmpty)
        await f.posted("Unsent text from last time was saved as a draft.")
    }

    @Test func keptTextThatCantBeStoredYetWaitsAndSaysSo() async throws {
        let f = ComposeFixture()
        let email = try await workEmail(f)
        let recovery = InMemoryDraftRecovery()
        f.compose.recovery = recovery
        f.recorder.failCreates(with: .unavailable("offline"))
        recovery.save(record("6F1D2C3B-0000-4000-8000-00000000B005", email: email, body: "Kept-B005"))

        let first = try #require(f.compose.recoverKeptText())
        await first.value
        #expect(recovery.keptRecords().count == 1, "the text stays for the next launch")
        await f.posted("Unsent text from last time couldn't be saved as a draft yet.")

        // The next launch
        f.recorder.failCreates(with: nil)
        let second = try #require(f.compose.recoverKeptText())
        await second.value
        #expect(recovery.keptRecords().isEmpty)
        let stored = try await rows(f, containing: "Kept-B005")
        #expect(stored.count == 1)
        await f.posted("Unsent text from last time couldn't be saved as a draft yet.",
                       "Unsent text from last time was saved as a draft.")
    }

    @Test func storingKeptTextGivesItsFoldersAFreshDate() async throws {
        let dir = TemporaryDirectory("oh-kept-text-dates", isDirectory: true)
        let f = ComposeFixture()
        let email = try await workEmail(f)
        let recovery = FileDraftRecovery(directory: dir.url)
        f.compose.recovery = recovery
        let claims = DraftFolderClaims()
        f.compose.draftFolders = claims
        // The kept files sit in the gone draft's folder, which nothing changed for two hours
        let gone = "6F1D2C3B-0000-4000-8000-00000000B006"
        let filesFolder = dir.url.appendingPathComponent(gone, isDirectory: true)
        try FileManager.default.createDirectory(at: filesFolder, withIntermediateDirectories: true)
        try Self.pdf.write(to: filesFolder.appendingPathComponent("plan.pdf"))
        let old = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: filesFolder.path)
        let attachment = DraftAttachmentInfo(localPath: "Drafts/\(gone)/plan.pdf", filename: "plan.pdf",
                                             mimeType: "application/pdf", size: Self.pdf.count)
        recovery.save(record("6F1D2C3B-0000-4000-8000-00000000B007", email: email, body: "Kept-B007",
                             attachments: [attachment]))
        recovery.waitForPendingWrites()

        let recovering = try #require(f.compose.recoverKeptText())
        await recovering.value
        recovery.waitForPendingWrites()

        let attributes = try FileManager.default.attributesOfItem(atPath: filesFolder.path)
        let changed = try #require(attributes[.modificationDate] as? Date)
        #expect(changed > old.addingTimeInterval(3600), "a sweep by another Mail process gives it the full grace")
        #expect(claims.claimed.contains(gone), "this process's sweep leaves it alone")
        #expect(recovery.keptRecords().isEmpty)
    }

    @Test func markingAFolderInUseNeverMakesOne() {
        let dir = TemporaryDirectory("oh-kept-text-mark", isDirectory: true)
        let recovery = FileDraftRecovery(directory: dir.url)
        let missing = "6F1D2C3B-0000-4000-8000-00000000B008"
        recovery.markInUse([missing])
        recovery.waitForPendingWrites()
        let path = dir.url.appendingPathComponent(missing, isDirectory: true).path
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func quitWaitsForRecordRemovalsToReachTheDisk() async {
        let f = ComposeFixture()
        await f.loaded()
        let recovery = CountingRecovery()
        f.compose.recovery = recovery
        await f.compose.prepareForQuit()
        #expect(recovery.waits == 1)
    }

    @Test func aKeptRecordNamesItsAccountTheWayTheStoreReadsIt() throws {
        let data = try JSONEncoder().encode(record("x", account: AccountID(7), email: "me@example.com", body: "Shape"))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let kept = try #require(object?["kept"] as? [String: Any])
        let account = try #require(kept["account"] as? NSNumber)
        #expect(account.int64Value == 7)
        #expect(kept["accountEmail"] as? String == "me@example.com")
    }

    @Test func onlyTheAccountWithTheSameAddressMatches() {
        let account = Account(id: ComposeFixture.work, email: "me@example.com", displayName: nil, alias: nil,
                              health: .active)
        let sameAddress = record("a", email: "ME@Example.com", body: "Match").kept?.belongs(to: account)
        let otherAddress = record("b", email: "someone@example.com", body: "Match").kept?.belongs(to: account)
        let noAddress = record("c", email: nil, body: "Match").kept?.belongs(to: account)
        let otherID = record("d", account: AccountID(2), email: "me@example.com", body: "Match").kept?
            .belongs(to: account)
        #expect(sameAddress == true)
        #expect(otherAddress == false)
        #expect(noAddress == false)
        #expect(otherID == false)
    }

    @Test func theRecoveryNoticeSaysWhatBecameOfEachRecord() {
        #expect(ComposeManager.keptTextNotice(stored: 0, waiting: 0, dropped: 0) == nil)
        let two = ComposeManager.keptTextNotice(stored: 2, waiting: 0, dropped: 0)
        #expect(two == "Unsent text from last time was saved as 2 drafts.")
        let mixed = ComposeManager.keptTextNotice(stored: 1, waiting: 2, dropped: 1)
        let expected = [
            "Unsent text from last time was saved as a draft.",
            "2 unsent texts from last time couldn't be saved as drafts yet. Mail tries again next time it opens.",
            "Unsent text from an account that's no longer in Mail wasn't saved.",
        ].joined(separator: " ")
        #expect(mixed == expected)
    }

    @Test func schedulesWhoseTimeOnlyPassedAreNotCalledUnrestorable() {
        let passed = ComposeManager.unparkedSuffix(passed: 2, failed: 0)
        #expect(passed == "Their scheduled times have passed, so those are drafts now.")
        let failed = ComposeManager.unparkedSuffix(passed: 0, failed: 3)
        #expect(failed == "3 schedules couldn't be put back, so those are drafts now.")
        let mixed = ComposeManager.unparkedSuffix(passed: 1, failed: 1)
        #expect(mixed == "Some schedules couldn't be put back and others had passed, so those are drafts now.")
        let none = ComposeManager.unparkedSuffix(passed: 0, failed: 0)
        #expect(none == nil)
    }
}

// Counts the waits for pending writes; everything else goes to an in-memory store
private final class CountingRecovery: DraftRecoveryStoring, Sendable {
    private let inner = InMemoryDraftRecovery()
    private let count = Mutex(0)

    var waits: Int { count.withLock { $0 } }

    func save(_ record: DraftRecoveryRecord) { inner.save(record) }
    func load(_ draft: DraftKey, version: Int) -> DraftRecoveryRecord? { inner.load(draft, version: version) }
    func remove(_ draft: DraftKey) { inner.remove(draft) }
    func keptRecords() -> [DraftRecoveryRecord] { inner.keptRecords() }
    func waitForPendingWrites() { count.withLock { $0 += 1 } }
}
