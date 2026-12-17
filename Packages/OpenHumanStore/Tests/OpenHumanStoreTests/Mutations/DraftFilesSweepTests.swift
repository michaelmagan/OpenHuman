import Foundation
import GRDB
import OpenHumanCore
import Testing
@testable import OpenHumanStore

// Files staged for a draft under a composer's own id are never removed with the draft's folder. The sweep removes a
// folder only when no draft that can still be edited or sent, no unfinished operation, no open composer and no
// recovery record needs it, and nothing in it changed for an hour.
@Suite struct DraftFilesSweepTests {
    static let windowFolder = "6F1D2C3B-0000-4000-8000-00000000A001"
    static let pdf = Data("%PDF-1.4 synthetic sweep attachment".utf8)

    private struct Fixture {
        let store: MailStore
        let account: AccountID
        let dir: URL
    }

    private func fixture() throws -> Fixture {
        let (store, dir) = try openTemp()
        let account = try store.addAccount(email: "me@example.com", displayName: "Me", scopes: ["gmail.readonly"])
        return Fixture(store: store, account: account, dir: dir)
    }

    // Writes a file where a composer stages it and returns the path a draft row stores
    private func stage(_ f: Fixture, folder: String, name: String = "plan.pdf") throws -> String {
        let url = f.store.location.draftsDirectory.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Self.pdf.write(to: url.appendingPathComponent(name))
        return "Drafts/\(folder)/\(name)"
    }

    private func exists(_ f: Fixture, _ localPath: String) -> Bool {
        FileManager.default.fileExists(atPath: f.store.location.directory.appendingPathComponent(localPath).path)
    }

    private func draft(_ f: Fixture, attaching path: String) throws -> DraftID {
        let attachment = DraftAttachment(localPath: path, filename: "plan.pdf", mimeType: "application/pdf",
                                         size: Self.pdf.count, isInline: false)
        let content = DraftContent(from: EmailAddress(email: "me@example.com"),
                                   to: [EmailAddress(name: "Bob", email: "bob@example.com")], cc: [], bcc: [],
                                   subject: "Plan", bodyHTML: "<p>Attached</p>", bodyText: nil,
                                   attachments: [attachment])
        return try f.store.createDraft(account: f.account, mode: .new, replyTo: nil, content: content, origin: .user,
                                       reviewState: .none, agentNote: nil, extraHeaders: [:])
    }

    private func setState(_ f: Fixture, _ id: DraftID, _ state: String) throws {
        try f.store.write { db in
            try db.execute(sql: "UPDATE drafts SET state = ? WHERE draft_uuid = ?", arguments: [state, id.rawValue])
        }
    }

    private func finishOperations(_ f: Fixture) throws {
        try f.store.write { db in
            try db.execute(sql: "UPDATE pending_operations SET status = 'succeeded' WHERE status IN ('pending', 'in_flight')")
        }
    }

    private var afterTheGrace: Date { Date().addingTimeInterval(DraftFiles.orphanGrace + 60) }

    @Test func aPendingSendsFilesAreNeverSwept() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let path = try stage(f, folder: Self.windowFolder)
        let id = try draft(f, attaching: path)
        _ = try f.store.send(id, undoWindow: .seconds(10), origin: .app)

        let farLater = Date().addingTimeInterval(DraftFiles.orphanGrace * 48)
        #expect(f.store.sweepDraftFiles(claims: DraftFolderClaims(), now: farLater).isEmpty)
        #expect(exists(f, path), "the send still reads the file")

        // Even a row that already reads as sent keeps its files while its operations are unfinished
        try setState(f, id, "sent")
        #expect(f.store.sweepDraftFiles(claims: DraftFolderClaims(), now: farLater).isEmpty)
        #expect(exists(f, path))
    }

    @Test func aSentDraftsFilesUnderItsComposersIdAreSweptOnceTheGraceHasPassed() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let path = try stage(f, folder: Self.windowFolder)
        let id = try draft(f, attaching: path)
        _ = try f.store.send(id, undoWindow: .zero, origin: .app)
        try finishOperations(f)
        try setState(f, id, "sent")

        #expect(f.store.sweepDraftFiles(claims: DraftFolderClaims()).isEmpty, "a folder changed within the hour stays")
        #expect(exists(f, path))
        #expect(f.store.sweepDraftFiles(claims: DraftFolderClaims(), now: afterTheGrace) == [Self.windowFolder])
        #expect(!exists(f, path))
    }

    @Test func liveDraftsOpenComposersAndRecoveryRecordsKeepTheirFolders() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        // A draft still being written, its files under its composer's id
        let editing = try stage(f, folder: Self.windowFolder)
        let id = try draft(f, attaching: editing)
        // Its own folder, as the remote cache and recovery record use it
        let own = try stage(f, folder: id.rawValue, name: "cache.bin")
        // A composer's folder with no draft yet
        let claimed = try stage(f, folder: "6F1D2C3B-0000-4000-8000-00000000A002")
        // Text kept as a new draft and not stored yet
        let recordFolder = "6F1D2C3B-0000-4000-8000-00000000A003"
        let record = try stage(f, folder: recordFolder, name: "draft.json")
        let recordFile = try stage(f, folder: recordFolder, name: "kept.pdf")
        // Nothing needs this one
        let orphan = try stage(f, folder: "6F1D2C3B-0000-4000-8000-00000000A004")

        let claims = DraftFolderClaims()
        claims.claim("6F1D2C3B-0000-4000-8000-00000000A002")
        let removed = f.store.sweepDraftFiles(claims: claims, now: afterTheGrace)
        #expect(removed == ["6F1D2C3B-0000-4000-8000-00000000A004"])
        #expect(exists(f, editing) && exists(f, own) && exists(f, claimed))
        #expect(exists(f, record) && exists(f, recordFile), "a folder with a recovery record is never swept")
        #expect(!exists(f, orphan))
    }

    @Test func aDiscardedDraftsLeftoverFolderIsSwept() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let path = try stage(f, folder: Self.windowFolder)
        let id = try draft(f, attaching: path)
        try setState(f, id, "discarded")
        try finishOperations(f)
        #expect(f.store.sweepDraftFiles(claims: DraftFolderClaims(), now: afterTheGrace) == [Self.windowFolder])
        #expect(!exists(f, path))
    }

    // A recovery record as compose writes it; `kept` is set only for text kept as a new draft and not stored yet
    private func writeRecord(_ f: Fixture, folder: String, keptBy account: AccountID?) throws {
        let kept = account.map { ",\"kept\":{\"account\":\($0.rawValue),\"accountEmail\":\"me@example.com\"}" } ?? ""
        let json = "{\"draftID\":\"\(folder)\",\"version\":0\(kept)}"
        let url = f.store.location.draftsDirectory.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url.appendingPathComponent(DraftFiles.recoveryRecordName))
        try Self.pdf.write(to: url.appendingPathComponent("kept.pdf"))
    }

    private func folderExists(_ f: Fixture, _ folder: String) -> Bool {
        let url = f.store.location.draftsDirectory.appendingPathComponent(folder, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path)
    }

    @Test func removingAnAccountRemovesItsKeptTextAndNothingElse() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let other = try f.store.addAccount(email: "other@example.com", displayName: "Other", scopes: ["gmail.readonly"])
        let mine = "6F1D2C3B-0000-4000-8000-00000000A005"
        let theirs = "6F1D2C3B-0000-4000-8000-00000000A006"
        let ordinary = "6F1D2C3B-0000-4000-8000-00000000A007"
        try writeRecord(f, folder: mine, keptBy: f.account)
        try writeRecord(f, folder: theirs, keptBy: other)
        try writeRecord(f, folder: ordinary, keptBy: nil)

        let found = DraftFiles.keptRecordFolders(of: f.account, in: f.store.location.draftsDirectory,
                                                 fileManager: .default)
        #expect(found == [mine])
        try f.store.removeAccountData(f.account) { _ in }
        #expect(!folderExists(f, mine), "a removed account's kept text and files don't stay on disk")
        #expect(folderExists(f, theirs), "another account's kept text stays")
        #expect(folderExists(f, ordinary), "a record without kept text is left to its draft")
    }

    @Test func foldersArePickedOutOfStoredPathsAndJSON() {
        #expect(DraftFiles.folder(ofLocalPath: "Drafts/abc/plan.pdf") == "abc")
        #expect(DraftFiles.folder(ofLocalPath: "Attachments/abc/plan.pdf") == nil)
        #expect(DraftFiles.folder(ofLocalPath: "Drafts/../plan.pdf") == nil)
        #expect(DraftFiles.folder(ofLocalPath: nil) == nil)
        let json = #"[{"localPath":"Drafts\/one\/a.pdf"},{"localPath":"Drafts/two/b.pdf"}]"#
        #expect(DraftFiles.folders(mentionedIn: json) == ["one", "two"])
    }
}
