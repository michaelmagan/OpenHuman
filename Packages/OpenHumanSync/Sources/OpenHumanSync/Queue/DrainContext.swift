import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

struct DrainContext: Sendable {
    let account: AccountID
    let store: MailStore
    let api: any GmailAPI
    let clock: any OHClock
    let labels: LabelBook
    let log = Log(.queue)

    init(account: AccountID, store: MailStore, api: any GmailAPI, clock: any OHClock) {
        self.account = account
        self.store = store
        self.api = api
        self.clock = clock
        labels = LabelBook(account: account, store: store, api: api)
    }

    func message(for draft: DraftListItem) async throws -> DraftMessage {
        try await build(draft).message
    }

    struct DraftBuild: Sendable {
        let message: DraftMessage
        // The Gmail message the remote attachment bytes came from, when the draft has any
        let remoteSource: String?
        let remoteKeys: Set<DraftRemoteCache.Key>
    }

    func build(_ draft: DraftListItem) async throws -> DraftBuild {
        let item = try store.accounts().first { $0.id == account }
        let keys = Self.remoteKeys(of: draft)
        let cache = keys.isEmpty ? nil : remoteCache(for: draft.id)
        // Why: with a remote conflict the Gmail copy changed under us; read it rather than trust bytes from before
        var cached: (messageID: String, data: [DraftRemoteCache.Key: Data])?
        if !draft.hasRemoteConflict, let cache, let id = draft.gmailMessageID?.rawValue,
           let data = cache.data(for: keys, messageID: id) {
            cached = (id, data)
        }
        let remote = cached == nil ? try await gmailDraftParts(of: draft) : nil
        if let remote { cache?.begin(messageID: remote.messageID) }
        let source = RemoteSource(parts: remote, cached: cached?.data ?? [:], cache: cache)
        defer { if remote != nil, let cache { dropCacheIfDraftGone(draft.id, cache) } }
        // Why: `make` asks for the attachments in order; counting the calls tells two equal attachments apart, where
        // looking the value up again would give both the first one's position and bytes
        var position = 0
        let message = try await DraftMessage.make(draft, account: item, date: clock.now) { attachment in
            position += 1
            return try await self.attachmentData(attachment, of: draft, source: source, index: position)
        }
        return DraftBuild(message: message, remoteSource: cached?.messageID ?? remote?.messageID, remoteKeys: keys)
    }

    // After an upload, Gmail's new draft message holds the bytes this build used
    func noteUploaded(_ build: DraftBuild, draft: DraftID, gmailMessageID: String) {
        guard let source = build.remoteSource, let cache = remoteCache(for: draft) else { return }
        cache.restamp(from: source, to: gmailMessageID, keeping: build.remoteKeys)
        dropCacheIfDraftGone(draft, cache)
    }

    func remoteCache(for draft: DraftID) -> DraftRemoteCache? {
        DraftRemoteCache(draftsDirectory: store.location.draftsDirectory, draft: draft)
    }

    // Why: a discard or send removes the draft folder; a write racing it must not leave attachment bytes behind
    private func dropCacheIfDraftGone(_ id: DraftID, _ cache: DraftRemoteCache) {
        let live: [DraftState] = [.editing, .scheduled, .sending, .failed]
        if let row = try? store.draft(id), live.contains(row.state) { return }
        cache.clear()
    }

    struct GmailDraftParts: Sendable {
        let messageID: String
        let attachments: [ParsedAttachment]
    }

    struct RemoteSource: Sendable {
        var parts: GmailDraftParts?
        var cached: [DraftRemoteCache.Key: Data] = [:]
        var cache: DraftRemoteCache?
    }

    static func isRemote(_ attachment: DraftAttachment) -> Bool {
        attachment.localPath == nil && attachment.sourceAttachmentID == nil
    }

    static func remoteKey(_ attachment: DraftAttachment, of draft: DraftListItem, index: Int) -> DraftRemoteCache.Key {
        let position = draft.content.attachments.prefix(index - 1).filter { sameIdentity($0, attachment) }.count
        return DraftRemoteCache.Key(filename: attachment.filename, mimeType: attachment.mimeType,
                                    contentID: attachment.contentID, isInline: attachment.isInline, position: position)
    }

    static func remoteKeys(of draft: DraftListItem) -> Set<DraftRemoteCache.Key> {
        Set(draft.content.attachments.enumerated().filter { isRemote($0.element) }.map { offset, attachment in
            remoteKey(attachment, of: draft, index: offset + 1)
        })
    }

    static func sameIdentity(_ a: DraftAttachment, _ b: DraftAttachment) -> Bool {
        a.filename == b.filename && a.mimeType.lowercased() == b.mimeType.lowercased()
            && a.contentID == b.contentID && a.isInline == b.isInline
    }

    // An attachment that arrived with a draft written elsewhere has no local copy; its bytes are in the Gmail draft
    func gmailDraftParts(of draft: DraftListItem) async throws -> GmailDraftParts? {
        guard let id = draft.gmailDraftID, draft.content.attachments.contains(where: Self.isRemote) else {
            return nil
        }
        let remote: GmailDraft
        do {
            remote = try await api.getDraft(id: id.rawValue, format: .full)
        } catch GmailError.notFound {
            return nil
        }
        guard let message = remote.message, let payload = message.payload,
              let parsed = try? MIMEParser.parse(gmailPayload: payload.mimePart) else { return nil }
        return GmailDraftParts(messageID: message.id, attachments: GmailMapper.draftFiles(parsed))
    }

    // `index` is the attachment's 1-based position in the draft
    func attachmentData(_ attachment: DraftAttachment, of draft: DraftListItem,
                        source: RemoteSource, index: Int) async throws -> Data {
        if Self.isRemote(attachment) {
            return try await draftAttachmentData(attachment, of: draft, source: source, index: index)
        }
        if let path = attachment.localPath {
            let parts = path.split(separator: "/")
            guard !path.hasPrefix("/"), !parts.contains(".."), !parts.isEmpty,
                  let data = try? Data(contentsOf: store.location.directory.appendingPathComponent(path)) else {
                throw DraftMessage.Failure.attachmentMissing("attachment \(index): local file missing")
            }
            return data
        }
        guard let aid = attachment.sourceAttachmentID, let original = draft.replyToMessageID else {
            throw DraftMessage.Failure.attachmentMissing("attachment \(index): no source")
        }
        let fetcher = AttachmentFetcher(account: account, store: store, api: api, storeDirectory: store.location.directory)
        let file = try await fetcher.attachmentFile(message: original, attachment: aid, priority: .queue)
        guard let data = try? Data(contentsOf: file) else {
            throw DraftMessage.Failure.attachmentMissing("attachment \(index): cached file unreadable")
        }
        return data
    }

    func draftAttachmentData(_ attachment: DraftAttachment, of draft: DraftListItem, source: RemoteSource,
                             index: Int) async throws -> Data {
        let key = Self.remoteKey(attachment, of: draft, index: index)
        if let cached = source.cached[key] { return cached }
        let matches = source.parts?.attachments.filter {
            $0.filename == attachment.filename && $0.mimeType.lowercased() == attachment.mimeType.lowercased()
                && $0.contentID == attachment.contentID && $0.isInline == attachment.isInline
        } ?? []
        guard let remote = source.parts, key.position < matches.count else {
            throw DraftMessage.Failure.attachmentMissing("attachment \(index): no source")
        }
        let part = matches[key.position]
        let data: Data
        if let aid = part.gmailAttachmentID {
            if part.size > AttachmentFetcher.maxBytes { throw AttachmentFetcher.Failure.tooLarge(part.size) }
            do {
                data = try await api.getAttachment(messageID: remote.messageID, attachmentID: aid)
            } catch GmailError.notFound {
                throw DraftMessage.Failure.attachmentMissing("attachment \(index): no longer in the Gmail draft")
            }
        } else if let inline = part.inlineData {
            data = inline
        } else {
            throw DraftMessage.Failure.attachmentMissing("attachment \(index): no source")
        }
        guard data.count <= AttachmentFetcher.maxBytes else { throw AttachmentFetcher.Failure.tooLarge(data.count) }
        source.cache?.save(data, for: key, messageID: remote.messageID)
        return data
    }

    func labelNames(ofMessage id: GmailMessageID?) throws -> [String] {
        guard let id, let item = try store.message(account: account, gmailMessageID: id) else { return [] }
        return try labels.names(of: item.labelIDs.map(\.rawValue)).keys.sorted()
    }
}
