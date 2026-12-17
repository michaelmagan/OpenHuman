import Foundation
import MailModel

extension ComposeManager {
    /// Stores as drafts the text that composers kept as new drafts and never stored: a crash, a quit or a close whose
    /// save failed left it only in its record. Each record goes once its text is in a draft row. One that can't be
    /// stored yet stays for the next launch; one whose account is gone, or whose id now belongs to another account,
    /// goes without being stored. The person is told once what became of them.
    @discardableResult
    func recoverKeptText() -> Task<Void, Never>? {
        guard let commands = environment.commands else { return nil }
        // A composer of this process still holds its own kept text
        let live = Set(knownSessions.map { $0.keptTextKey.rawValue })
        let records = recovery.keptRecords().filter { !live.contains($0.draftID) }
        guard !records.isEmpty else { return nil }
        let recovery = self.recovery
        let claims = draftFolders
        let accountList = environment.data.accounts()
        let task = Task { [weak self] in
            // Accounts that can't be read: nothing is dropped, every record waits for the next launch
            let accounts = await Self.first(accountList)
            var stored = 0, waiting = 0, dropped = 0
            for record in records {
                guard let kept = record.kept else { continue }
                guard let accounts else {
                    waiting += 1
                    continue
                }
                // Why: SQLite gives a removed account's id to the next account added. Text is never stored in an
                // account other than the one it was written in
                guard let account = accounts.first(where: { $0.id == kept.account }), kept.belongs(to: account) else {
                    recovery.remove(DraftKey(record.draftID))
                    dropped += 1
                    continue
                }
                // Why: once the record goes, nothing but the new draft row keeps its files from the sweep of unused
                // draft folders, and a sweep may have read the rows before that draft existed. Claimed before the
                // record goes, for as long as Mail runs, the folders are safe either way; a fresh date covers a
                // sweep by another Mail process
                let folders = Self.folders(of: record)
                for folder in folders { claims.claim(folder) }
                recovery.markInUse(folders)
                let created: (key: DraftKey, version: Int)
                do {
                    created = try await Self.storeKept(kept, commands: commands)
                } catch {
                    waiting += 1
                    continue
                }
                // The text as typed, for when the draft is opened, then the kept record: on one queue, in this order
                recovery.save(DraftRecoveryRecord(draftID: created.key.rawValue, version: created.version,
                                                  document: record.document, quotedText: record.quotedText,
                                                  includeSignature: record.includeSignature))
                recovery.markInUse(folders)
                recovery.remove(DraftKey(record.draftID))
                stored += 1
            }
            guard let self, let text = Self.keptTextNotice(stored: stored, waiting: waiting, dropped: dropped) else {
                return
            }
            let failed = waiting + dropped > 0
            self.environment.notices.post(text, style: failed ? .error : .info,
                                          duration: failed ? NoticeCenter.toastDuration : NoticeCenter.infoDuration)
        }
        track(task)
        return task
    }

    // Why: the message a kept reply answered is often gone for good, which is how its draft went in the first place.
    // The text is then stored outside the conversation rather than failing at every launch
    static func storeKept(_ kept: KeptDraftText, commands: any MailCommanding) async throws
        -> (key: DraftKey, version: Int) {
        do {
            return try await commands.createDraft(kept.input)
        } catch MailPortError.notFound(_) where kept.mode == .reply || kept.mode == .replyAll {
            return try await commands.createDraft(kept.unthreadedInput)
        }
    }

    /// What recovering kept text says, in one notice: what was stored, what waits for the next launch and what was
    /// not stored because its account is gone.
    static func keptTextNotice(stored: Int, waiting: Int, dropped: Int) -> String? {
        var parts: [String] = []
        if stored == 1 {
            parts.append(String(localized: "Unsent text from last time was saved as a draft."))
        } else if stored > 1 {
            parts.append(String(localized: "Unsent text from last time was saved as \(stored) drafts."))
        }
        if waiting == 1 {
            parts.append(String(localized: "Unsent text from last time couldn't be saved as a draft yet. Mail tries again next time it opens."))
        } else if waiting > 1 {
            parts.append(String(localized: "\(waiting) unsent texts from last time couldn't be saved as drafts yet. Mail tries again next time it opens."))
        }
        if dropped == 1 {
            parts.append(String(localized: "Unsent text from an account that's no longer in Mail wasn't saved."))
        } else if dropped > 1 {
            parts.append(String(localized: "\(dropped) unsent texts from accounts that are no longer in Mail weren't saved."))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // The record's own folder and every folder its files sit in
    static func folders(of record: DraftRecoveryRecord) -> Set<String> {
        var folders: Set<String> = [record.draftID]
        for attachment in record.kept?.fields.attachments ?? [] {
            let parts = (attachment.localPath ?? "").split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 3, parts[0] == "Drafts", !parts[1].isEmpty { folders.insert(String(parts[1])) }
        }
        return folders
    }

    // Every composer this manager still has, shown or waiting on a send, a discard or a schedule
    private var knownSessions: [ComposeSession] {
        var all = sessions
        all.append(contentsOf: held.values.map(\.session))
        all.append(contentsOf: goingOut.values.map(\.session))
        all.append(contentsOf: pendingDiscards.values.map(\.session))
        all.append(contentsOf: pendingThreadDiscards.values.flatMap(\.sessions))
        all.append(contentsOf: scheduled.values)
        return all
    }
}
