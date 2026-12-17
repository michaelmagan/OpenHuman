import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

extension MailEngine {
    // `carriesQuote`: `initial` is a whole message that already holds its quote and forwarded files (a composer that
    // keeps its text as a new draft); only the threading headers come from the original
    public func newDraft(account: AccountID, mode: ComposeMode, replyTo: GmailMessageID?,
                         origin: DraftOrigin, initial: DraftContent? = nil,
                         carriesQuote: Bool = false) async throws -> NewDraft {
        try checkMailWrite([account], what: "newDraft")
        var replyTo = replyTo
        // Why: a kept draft usually exists because its conversation was deleted forever elsewhere, which removes the
        // original too. The kept text is saved without threading rather than not at all
        if carriesQuote, let original = replyTo, try store.message(account: account, gmailMessageID: original) == nil {
            replyTo = nil
        }
        let skeleton = try await replySkeleton(account: account, mode: mode, replyTo: replyTo)
        let forwarded = carriesQuote ? [] : try forwardedAttachments(account: account, mode: mode, replyTo: replyTo,
                                                                     quotedHTML: skeleton?.quotedHTML)
        let byAgent = origin != .user
        var headers = ComposeSupport.threadingHeaders(skeleton)
        if byAgent { headers[ComposeSupport.originHeader] = origin.rawValue }
        let content = carriesQuote ? ComposeSupport.merge(initial, nil)
                                   : ComposeSupport.merge(initial, skeleton, forwarded: forwarded)
        let id = try store.createDraft(account: account, mode: mode, replyTo: replyTo, content: content,
                                       origin: origin,
                                       reviewState: byAgent ? .pending : .none, agentNote: nil, extraHeaders: headers)
        if byAgent { try await saveRemotelyNow(id, account: account) }
        return NewDraft(id: id, version: 1, skeleton: try skeleton.map { try withThread($0, of: id) })
    }

    public func saveDraft(_ id: DraftID, content: DraftContent, expectedVersion: Int?) async throws -> Int {
        let draft = try requireDraft(id)
        try checkMailWrite([draft.accountID], what: "saveDraft")
        let version = try store.updateDraft(id, content: content, expectedVersion: expectedVersion)
        if version == draft.localVersion, !draft.isDirty { return version }
        if configuration.role == .app {
            await debouncer().noteEdit(id)
        } else {
            try await saveRemotelyNow(id, account: draft.accountID)
        }
        return version
    }

    // Why: closing a composer flushes; an unchanged draft uploads nothing, so a draft deleted elsewhere stays deleted
    public func flushDraft(_ id: DraftID) async throws {
        let draft = try requireDraft(id)
        try checkMailWrite([draft.accountID], what: "flushDraft")
        await cancelRemoteSave(id)
        guard draft.isDirty else { return }
        try await saveRemotelyNow(id, account: draft.accountID)
    }

    // Delete in Drafts: discards every draft of the conversations, never their other messages
    public func discardDrafts(in threads: [ThreadRef]) async throws {
        let accounts = Set(threads.map(\.accountID))
        try checkMailWrite(accounts, what: "discardDrafts")
        let discarded = try store.discardDrafts(in: threads)
        for id in discarded { await cancelRemoteSave(id) }
        await poke(accounts)
    }

    public func discardDraft(_ id: DraftID) async throws {
        let draft = try requireDraft(id)
        try checkMailWrite([draft.accountID], what: "discardDraft")
        await cancelRemoteSave(id)
        _ = try store.discardDraft(id)
        await poke([draft.accountID])
    }

    public func send(_ id: DraftID, authorization: SendAuthorization, undoWindow: Duration?) async throws -> SendReceipt {
        try EnginePolicy.checkSend(role: configuration.role, what: "send")
        let draft = try requireDraft(id)
        try checkGrants([draft.accountID], what: "send")
        await cancelRemoteSave(id)
        let receipt: SendReceipt
        switch authorization {
        case .userConfirmed:
            let window = try undoWindow ?? Self.undoWindow(storedSeconds: store.setting(.undoSendSeconds, scope: .global))
            receipt = try store.send(id, undoWindow: window, origin: .app)
        case .scheduled:
            receipt = try store.send(id, undoWindow: .zero, origin: .scheduler)
        }
        await poke([draft.accountID])
        return receipt
    }

    static func undoWindow(storedSeconds: Int) -> Duration {
        let range = SettingKey<Int>.undoSendSecondsRange
        return .seconds(min(max(storedSeconds, range.lowerBound), range.upperBound))
    }

    public func cancelSend(_ receipt: SendReceipt) async throws -> Bool {
        guard configuration.role == .app else { throw EngineError.sendNotAllowed }
        return try store.cancelSend(receipt)
    }

    public func sendNow(_ receipt: SendReceipt) async throws -> Bool {
        try EnginePolicy.checkSend(role: configuration.role, what: "sendNow")
        let done = try store.sendNow(receipt)
        if let account = try store.draft(receipt.draftID)?.accountID { await poke([account]) }
        return done
    }

    public func scheduleSend(_ id: DraftID, at: Date) async throws {
        try await scheduleSend(id, at: at, onlyIfNoReply: false)
    }

    public func scheduleSend(_ id: DraftID, at: Date, onlyIfNoReply: Bool) async throws {
        try EnginePolicy.checkSend(role: configuration.role, what: "scheduleSend")
        guard at > configuration.clock.now else { throw StoreError.conflict("the scheduled time has passed") }
        let draft = try requireDraft(id)
        try checkGrants([draft.accountID], what: "scheduleSend")
        await cancelRemoteSave(id)
        try store.scheduleSend(id, at: at, onlyIfNoReply: onlyIfNoReply)
        await poke([draft.accountID])
    }

    public func cancelScheduledSend(_ id: DraftID) async throws {
        guard configuration.role == .app else { throw EngineError.sendNotAllowed }
        let draft = try requireDraft(id)
        try checkMailWrite([draft.accountID], what: "cancelScheduledSend")
        try store.cancelScheduledSend(id)
        await poke([draft.accountID])
    }

    public func createAgentDraft(account: AccountID, mode: ComposeMode, replyTo: GmailMessageID?,
                                 content: DraftContent, note: String?, origin: DraftOrigin) async throws -> DraftID {
        try checkMailWrite([account], what: "createAgentDraft")
        guard origin != .user else { throw StoreError.conflict("createAgentDraft needs origin agent or cli") }
        let skeleton = try await replySkeleton(account: account, mode: mode, replyTo: replyTo)
        var headers = ComposeSupport.threadingHeaders(skeleton)
        headers[ComposeSupport.originHeader] = origin.rawValue
        let id = try store.createDraft(account: account, mode: mode, replyTo: replyTo,
                                       content: ComposeSupport.merge(content, skeleton), origin: origin,
                                       reviewState: .pending, agentNote: note, extraHeaders: headers)
        try await saveRemotelyNow(id, account: account)
        return id
    }

    public func updateAgentDraft(_ id: DraftID, content: DraftContent, note: String?) async throws {
        let draft = try requireDraft(id)
        try checkMailWrite([draft.accountID], what: "updateAgentDraft")
        _ = try store.updateAgentDraft(id, content: ComposeSupport.agentUpdate(content, over: draft.content),
                                       agentNote: note)
        try await saveRemotelyNow(id, account: draft.accountID)
    }

    public func setReviewState(_ id: DraftID, _ state: DraftReviewState) async throws {
        let draft = try requireDraft(id)
        try checkMailWrite([draft.accountID], what: "setReviewState")
        try store.setReviewState(id, state)
        await poke([draft.accountID])
    }

    // Why: a composer that keeps its unsaved text as a new draft after this one was sent or deleted elsewhere needs the
    // bytes that exist only in this draft's Gmail copy; the new draft has no Gmail copy to read them from. Read from
    // the draft's local cache, then its Gmail draft, then its last Gmail message (which a send elsewhere keeps)
    public func draftRemoteAttachments(_ id: DraftID) async throws -> [RemoteDraftPart] {
        let draft = try requireDraft(id)
        try checkGrants([draft.accountID], what: "draftRemoteAttachments")
        let remote = draft.content.attachments.enumerated().filter { DrainContext.isRemote($0.element) }
        guard !remote.isEmpty else { return [] }
        let context = DrainContext(account: draft.accountID, store: store, api: try client(for: draft.accountID),
                                   clock: configuration.clock)
        var cached: [DraftRemoteCache.Key: Data] = [:]
        if !draft.hasRemoteConflict, let cache = context.remoteCache(for: id),
           let messageID = draft.gmailMessageID?.rawValue,
           let data = cache.data(for: DrainContext.remoteKeys(of: draft), messageID: messageID) {
            cached = data
        }
        var parts: DrainContext.GmailDraftParts?
        if cached.isEmpty {
            parts = try? await context.gmailDraftParts(of: draft)
            if parts == nil { parts = await lastGmailMessageParts(of: draft, api: context.api) }
        }
        let source = DrainContext.RemoteSource(parts: parts, cached: cached, cache: nil)
        var out: [RemoteDraftPart] = []
        for (offset, attachment) in remote {
            let data = try? await context.draftAttachmentData(attachment, of: draft, source: source, index: offset + 1)
            out.append(RemoteDraftPart(attachment: attachment, data: data))
        }
        return out
    }

    private func lastGmailMessageParts(of draft: DraftListItem, api: any GmailAPI) async -> DrainContext.GmailDraftParts? {
        guard let id = draft.gmailMessageID?.rawValue,
              let message = try? await api.getMessage(id: id, format: .full, metadataHeaders: [], priority: .interactive),
              let payload = message.payload,
              let parsed = try? MIMEParser.parse(gmailPayload: payload.mimePart) else { return nil }
        return DrainContext.GmailDraftParts(messageID: message.id, attachments: GmailMapper.draftFiles(parsed))
    }

    func requireDraft(_ id: DraftID) throws -> DraftListItem {
        guard let draft = try store.draft(id) else { throw StoreError.notFound("draft \(id.rawValue)") }
        return draft
    }

    func replySkeleton(account: AccountID, mode: ComposeMode, replyTo: GmailMessageID?) async throws -> ReplySkeleton? {
        guard mode != .new, let replyTo else { return nil }
        guard let message = try store.message(account: account, gmailMessageID: replyTo) else {
            throw StoreError.notFound("message \(replyTo.rawValue)")
        }
        var body = try store.body(message.id)
        if body == nil, configuration.role == .app, message.bodyState != .failed, let api = try? client(for: account) {
            do {
                _ = try await BodyFetcher(account: account, store: store, api: api).ensureBody(replyTo, priority: .interactive)
                body = try store.body(message.id)
            } catch {
                log.notice("account \(account.rawValue): quote body fetch failed (\(AccountSyncer.code(error)))")
            }
        }
        return try DraftSkeleton.skeleton(message: message, body: body, store: store, account: account, mode: mode)
    }

    func forwardedAttachments(account: AccountID, mode: ComposeMode, replyTo: GmailMessageID?,
                              quotedHTML: String?) throws -> [DraftAttachment] {
        guard mode == .forward, let replyTo,
              let message = try store.message(account: account, gmailMessageID: replyTo) else { return [] }
        return DraftSkeleton.forwardedAttachments(message.attachments, html: quotedHTML)
    }

    private func withThread(_ skeleton: ReplySkeleton, of draft: DraftID) throws -> ReplySkeleton {
        var out = skeleton
        guard skeleton.gmailThreadID != nil else { return out }
        out.gmailThreadID = try store.draft(draft)?.thread?.gmailThreadID.rawValue
        return out
    }

    func debouncer() -> DraftSaveDebouncer {
        if let draftDebouncer { return draftDebouncer }
        let debouncer = DraftSaveDebouncer(store: store, clock: configuration.clock) { [weak self] id, _ in
            Task { await self?.pokeAccount(ofDraft: id) }
        }
        draftDebouncer = debouncer
        return debouncer
    }

    func pokeAccount(ofDraft id: DraftID) async {
        guard let account = (try? store.draft(id))?.accountID else { return }
        await poke([account])
    }

    func cancelRemoteSave(_ id: DraftID) async {
        await draftDebouncer?.cancel(id)
    }

    // Why: autosave writes SQLite at once but the upload waits for a pause; a crash in that gap left the Gmail copy
    // old with nothing queued to update it, so at launch every draft with local changes gets its upload queued
    @discardableResult
    func queueUnsavedDraftUploads(_ account: AccountItem) -> [DraftID] {
        guard EnginePolicy.runsDrainer(account: account) else { return [] }
        let drafts: [DraftListItem]
        let ops: [OperationItem]
        do {
            drafts = try store.drafts(account: account.id, states: [.editing, .scheduled, .failed],
                                      limit: Self.catchUpDraftLimit)
            ops = try store.operations(account: account.id, statuses: [.pending, .inFlight, .failed],
                                       limit: Self.catchUpOperationLimit)
        } catch {
            log.error("account \(account.id.rawValue): draft catch-up skipped (\(AccountSyncer.code(error)))")
            return []
        }
        var queued: [DraftID] = []
        // Runs with no suspension point so a second launch of the same account cannot interleave
        for draft in drafts where Self.needsCatchUpUpload(draft, ops: ops) {
            do {
                _ = try store.saveDraftRemotely(draft.id)
                queued.append(draft.id)
            } catch {
                log.notice("draft \(draft.id.rawValue): catch-up upload skipped (\(String(describing: type(of: error))))")
            }
        }
        if !queued.isEmpty {
            log.notice("account \(account.id.rawValue): queued \(queued.count) unsaved draft upload(s)")
        }
        return queued
    }

    static let catchUpDraftLimit = 5_000
    static let catchUpOperationLimit = 5_000

    static func needsCatchUpUpload(_ draft: DraftListItem, ops: [OperationItem]) -> Bool {
        guard draft.isDirty, !draft.hasRemoteConflict else { return false }
        // A composer opened and never typed in: nothing worth a Gmail draft (closing it uploads or discards it)
        if draft.origin == .user, draft.gmailDraftID == nil, draft.localVersion <= 1 { return false }
        for op in ops {
            guard case let .upsertDraft(id, version) = op.payload, id == draft.id else { continue }
            if op.status == .pending || op.status == .inFlight { return false }
            // A permanent failure for this exact version is already shown; the next edit retries it
            if op.status == .failed, version == draft.localVersion { return false }
        }
        return true
    }

    func saveRemotelyNow(_ id: DraftID, account: AccountID) async throws {
        _ = try store.saveDraftRemotely(id)
        await poke([account])
    }
}

public struct RemoteDraftPart: Sendable, Hashable {
    public var attachment: DraftAttachment
    // Nil when the bytes could not be read from the cache or from Gmail
    public var data: Data?

    public init(attachment: DraftAttachment, data: Data?) {
        self.attachment = attachment
        self.data = data
    }
}

public enum DraftSkeleton {
    public static func content(store: any MailReading, account: AccountID, mode: ComposeMode,
                               replyTo: GmailMessageID?) throws -> DraftContent? {
        guard mode != .new, let replyTo else { return nil }
        guard let message = try store.message(account: account, gmailMessageID: replyTo) else {
            throw StoreError.notFound("message \(replyTo.rawValue)")
        }
        let body = try store.body(message.id)
        let skeleton = try skeleton(message: message, body: body, store: store, account: account, mode: mode)
        let forwarded = mode == .forward ? forwardedAttachments(message.attachments, html: skeleton?.quotedHTML) : []
        return skeleton.map { ComposeSupport.merge(nil, $0, forwarded: forwarded) }
    }

    // `html` is the forward's quote as the composer shows it (`ReplySkeleton.quotedHTML`, already cleaned), so a part
    // counts as shown only where the composer, which keeps an inline part only while its quote refers to it, agrees.
    // A picture that quote shows goes along as an inline part with the same Content-ID, so it resolves for the
    // recipient; every other part is a file with a chip. Why disposition is ignored for pictures only: some mailers
    // send a picture the HTML shows as an attachment, and the reader shows it inline; any other part the sender
    // marked as an attachment is one the user expects to see and send as a file
    public static func forwardedAttachments(_ attachments: [AttachmentItem], html: String?) -> [DraftAttachment] {
        let shown = referencedContentIDs(html ?? "")
        return attachments.map { item in
            let isPicture = item.mimeType.lowercased().hasPrefix("image/")
            if isPicture || item.isInline, let cid = item.contentID.map(bareContentID), isSendableContentID(cid),
               shown.contains(cid.lowercased()) {
                return DraftAttachment(sourceAttachmentID: item.id, filename: item.filename, mimeType: item.mimeType,
                                       size: item.size, contentID: cid, isInline: true)
            }
            return DraftAttachment(sourceAttachmentID: item.id, filename: item.filename, mimeType: item.mimeType,
                                   size: item.size, isInline: false)
        }
    }

    // The Content-IDs of the parts a forward can carry inline: pictures and inline parts whose Content-ID the MIME
    // builder accepts. The forward's quote keeps a cid: picture only when its part is one of these, and
    // `forwardedAttachments` then attaches that part inline
    public static func carriedContentIDs(_ attachments: [AttachmentItem]) -> Set<String> {
        Set(attachments.compactMap { item in
            guard item.mimeType.lowercased().hasPrefix("image/") || item.isInline,
                  let cid = item.contentID.map(bareContentID), isSendableContentID(cid) else { return nil }
            return cid.lowercased()
        })
    }

    static func bareContentID(_ cid: String) -> String {
        cid.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))
    }

    // Why: the MIME builder refuses a Content-ID outside printable ASCII; such a part goes as a file instead of
    // failing every upload of the forward
    static func isSendableContentID(_ cid: String) -> Bool {
        !cid.isEmpty && cid.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F && $0 != "<" && $0 != ">" }
    }

    // Every Content-ID a `cid:` reference in the HTML points at, lowercased and decoded as the reader decodes it
    // (`&amp;`, percent-encoding, angle brackets). `cid:logo2` does not show the part whose Content-ID is `logo`
    static func referencedContentIDs(_ html: String) -> Set<String> {
        var ids = Set<String>()
        var from = html.startIndex
        while let hit = html.range(of: "cid:", options: .caseInsensitive, range: from..<html.endIndex) {
            let end = html[hit.upperBound...].firstIndex { "\"'<> )\t\r\n".contains($0) } ?? html.endIndex
            let raw = String(html[hit.upperBound..<end]).replacingOccurrences(of: "&amp;", with: "&")
            let id = bareContentID(raw.removingPercentEncoding ?? raw)
            if !id.isEmpty { ids.insert(id.lowercased()) }
            from = end
        }
        return ids
    }

    static func logicalText(_ body: MessageBody) -> String? {
        guard let text = body.text else { return nil }
        switch body.textFormat {
        case .fixed: return text
        case .flowed: return FlowedText.decode(text, delSp: false)
        case .flowedDelSp: return FlowedText.decode(text, delSp: true)
        }
    }

    static func skeleton(message: MessageItem, body: MessageBody?, store: any MailReading, account: AccountID,
                         mode: ComposeMode) throws -> ReplySkeleton? {
        guard mode != .new else { return nil }
        guard let item = try store.accounts().first(where: { $0.id == account }) else {
            throw StoreError.notFound("account \(account.rawValue)")
        }
        let context = ReplyContext(messageID: message.rfc822MessageID, references: message.references,
                                   inReplyTo: message.inReplyTo, subject: message.subject, from: message.from,
                                   to: message.to, cc: message.cc, replyTo: message.replyTo,
                                   date: message.headerDate ?? message.date, htmlBody: body?.html,
                                   textBody: body.flatMap(logicalText), gmailThreadID: "",
                                   inlineContentIDs: mode == .forward ? carriedContentIDs(message.attachments) : nil)
        let replyMode: ReplyMode = mode == .forward ? .forward : (mode == .replyAll ? .replyAll : .reply)
        return ReplyComposer.skeleton(for: context, mode: replyMode,
                                      myAddresses: [item.email] + item.sendAs.map(\.email),
                                      locale: .current, timeZone: .current)
    }
}

enum ComposeSupport {
    static let originHeader = "X-OpenHuman-Origin"
    static let quoteMarker = "<div class=\"gmail_quote\" data-oh-quote=\"1\">"

    static func threadingHeaders(_ skeleton: ReplySkeleton?) -> [String: String] {
        var headers: [String: String] = [:]
        if let inReplyTo = skeleton?.inReplyTo { headers["In-Reply-To"] = inReplyTo }
        if let references = skeleton?.references, !references.isEmpty {
            headers["References"] = references.joined(separator: " ")
        }
        return headers
    }

    static func merge(_ initial: DraftContent?, _ skeleton: ReplySkeleton?,
                      forwarded: [DraftAttachment] = []) -> DraftContent {
        let base = initial ?? DraftContent(to: [], cc: [], bcc: [], subject: "", bodyHTML: "", attachments: [])
        guard let skeleton else { return base }
        var out = base
        if out.to.isEmpty { out.to = skeleton.to }
        if out.cc.isEmpty { out.cc = skeleton.cc }
        if out.subject.isEmpty { out.subject = skeleton.subject }
        // Why: content that already holds our quote is a whole message; adding the quote or forwarded files again sends
        // them twice
        guard !base.bodyHTML.contains(quoteMarker) else { return out }
        out.bodyHTML = base.bodyHTML + skeleton.quotedHTML
        out.bodyText = joinedText(base.bodyText, skeleton.quotedText)
        let present = Set(base.attachments.compactMap(\.sourceAttachmentID))
        out.attachments += forwarded.filter { $0.sourceAttachmentID.map { !present.contains($0) } ?? true }
        return out
    }

    static func agentUpdate(_ update: DraftContent, over stored: DraftContent) -> DraftContent {
        var out = update
        if out.to.isEmpty { out.to = stored.to }
        if out.cc.isEmpty { out.cc = stored.cc }
        if out.bcc.isEmpty { out.bcc = stored.bcc }
        if out.subject.isEmpty { out.subject = stored.subject }
        if out.from == nil { out.from = stored.from }
        // Why: the CLI and agent tools send no attachments; an update must not drop the files the draft carries
        if out.attachments.isEmpty { out.attachments = stored.attachments }
        guard let quote = stored.bodyHTML.range(of: quoteMarker) else { return out }
        out.bodyHTML = update.bodyHTML + stored.bodyHTML[quote.lowerBound...]
        if let attribution = firstQuoteLine(String(stored.bodyHTML[quote.lowerBound...])),
           let text = stored.bodyText, let start = text.range(of: attribution) {
            out.bodyText = joinedText(update.bodyText, String(text[start.lowerBound...]))
        }
        return out
    }

    static func joinedText(_ own: String?, _ quote: String) -> String {
        guard let own, !own.isEmpty else { return "\n\n" + quote }
        return own + "\n\n" + quote
    }

    static func firstQuoteLine(_ quoteHTML: String) -> String? {
        guard let open = quoteHTML.range(of: "<div class=\"gmail_attr\">"),
              let close = quoteHTML.range(of: "</div>", range: open.upperBound..<quoteHTML.endIndex) else { return nil }
        let inner = String(quoteHTML[open.upperBound..<close.lowerBound])
        let first = inner.components(separatedBy: "<br>").first ?? inner
        let text = first.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&amp;", with: "&")
        return text.isEmpty ? nil : text
    }
}
