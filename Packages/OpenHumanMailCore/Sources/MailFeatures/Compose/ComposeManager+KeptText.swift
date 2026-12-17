import Foundation
import MailModel

extension ComposeManager {
    /// Stores as drafts the text that composers kept as new drafts and never stored: a crash, a quit or a close whose
    /// save failed left it only in its record. Each record goes once its text is in a draft row; one that can't be
    /// stored stays for the next launch. The person is told once.
    @discardableResult
    func recoverKeptText() -> Task<Void, Never>? {
        guard let commands = environment.commands else { return nil }
        // A composer of this process still holds its own kept text
        let live = Set(knownSessions.map { $0.keptTextKey.rawValue })
        let records = recovery.keptRecords().filter { !live.contains($0.draftID) }
        guard !records.isEmpty else { return nil }
        let recovery = self.recovery
        let claims = draftFolders
        let task = Task { [weak self] in
            var stored = 0
            for record in records {
                guard let kept = record.kept else { continue }
                // Why: once the record goes, nothing but the new draft row keeps its files from the sweep of unused
                // draft folders, and a sweep may have read the rows before that draft existed. Claimed before the
                // record goes, for as long as Mail runs, the folders are safe either way
                for folder in Self.folders(of: record) { claims.claim(folder) }
                let created: (key: DraftKey, version: Int)
                do {
                    created = try await commands.createDraft(kept.input)
                } catch {
                    continue
                }
                // The text as typed, for when the draft is opened, then the kept record: on one queue, in this order
                recovery.save(DraftRecoveryRecord(draftID: created.key.rawValue, version: created.version,
                                                  document: record.document, quotedText: record.quotedText,
                                                  includeSignature: record.includeSignature))
                recovery.remove(DraftKey(record.draftID))
                stored += 1
            }
            guard stored > 0, let self else { return }
            let text = stored == 1
                ? String(localized: "Unsent text from last time was saved as a draft.")
                : String(localized: "Unsent text from last time was saved as \(stored) drafts.")
            self.environment.notices.post(text, style: .info, duration: NoticeCenter.infoDuration)
        }
        track(task)
        return task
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
