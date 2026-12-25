import Foundation
import MailActions
import MailModel
import MailRender
import Observation
import OpenHumanCore

@MainActor @Observable
public final class ComposeSession: Identifiable {
    public enum Placement: Hashable, Sendable {
        case modal
        case docked(ThreadKey)
        case window
    }

    public enum SaveState: Equatable, Sendable {
        case idle
        case saving
        case saved
        case localOnly(String)
        case failed(String)

        public var text: String? {
            switch self {
            case .idle: nil
            case .saving: String(localized: "Saving…")
            case .saved: String(localized: "Draft saved")
            case .localOnly(let why), .failed(let why): why
            }
        }
    }

    public struct Notice: Equatable, Sendable {
        public enum Kind: Sendable { case info, warning, error }
        public let kind: Kind
        public let text: String
        public let offersSendAgain: Bool

        public init(_ kind: Kind, _ text: String, offersSendAgain: Bool = false) {
            self.kind = kind
            self.text = text
            self.offersSendAgain = offersSendAgain
        }
    }

    public struct SendConfirmation: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case send
            case schedule(Date)
        }

        public let kind: Kind
        public let title: String
        public let message: String
        public let confirmTitle: String

        public init(kind: Kind, title: String, message: String, confirmTitle: String) {
            self.kind = kind
            self.title = title
            self.message = message
            self.confirmTitle = confirmTitle
        }
    }

    public struct PendingReminder: Equatable, Sendable {
        public let dueAt: Date
        public let kind: ReminderKind

        public init(dueAt: Date, kind: ReminderKind) {
            self.dueAt = dueAt
            self.kind = kind
        }
    }

    public struct SnippetInsertion: Identifiable, Sendable {
        public let id = UUID()
        public let snippet: SnippetInfo
        public let document: RichTextDocument
        public let range: Range<Int>?
        public let context: SnippetContext

        public init(snippet: SnippetInfo, document: RichTextDocument, range: Range<Int>?, context: SnippetContext) {
            self.snippet = snippet
            self.document = document
            self.range = range
            self.context = context
        }
    }

    public struct PendingReply: Equatable, Sendable {
        public let base: RichTextDocument
        public let insertion: String
        public let replacesAll: Bool
        public let revision: Int
    }

    public let id = UUID()
    public let account: Account
    public let mode: DraftMode
    public let thread: ThreadKey?
    public private(set) var replyTo: MessageKey?
    public private(set) var replyToGmailMessageID: GmailMessageID?
    public private(set) var draftKey: DraftKey? { didSet { if draftKey != oldValue { refreshOpenClaim() } } }
    public private(set) var version: Int?
    public var placement: Placement
    public internal(set) var isOpen = true { didSet { if isOpen != oldValue { refreshOpenClaim() } } }
    public internal(set) var isPreparing = false
    public private(set) var focusRequest = 0
    @ObservationIgnored public var focusHandled = 0

    public let to: RecipientFieldModel
    public let cc: RecipientFieldModel
    public let bcc: RecipientFieldModel
    public var subject = "" { didSet { if subject != oldValue { edited() } } }
    public var showsCc = false
    public var showsBcc = false
    public internal(set) var recipientDrag: RecipientDrag?
    @ObservationIgnored let recipientUndoBox = RecipientUndoBox()
    public var showsSubject: Bool
    public let fromChoices: [FromIdentity]
    public private(set) var from: FromIdentity
    public private(set) var fromReason: FromReason
    public var isFromPickerOpen = false
    public var includesSignature = true { didSet { if includesSignature != oldValue { edited() } } }
    // The body as last read from the editor. Typing only marks it out of date (`pendingBodyEditor`); every read of
    // `document` first brings it up to date, so saving, sending and AI always see the latest text and pictures
    private var storedDocument = RichTextDocument()
    public private(set) var document: RichTextDocument {
        get {
            syncBody()
            return storedDocument
        }
        set {
            dropPendingBody()
            storedDocument = newValue
            refreshBodyEmptiness(from: nil)
        }
    }
    // Changes only when the body turns empty or not, so views can follow typing without reading the body
    public private(set) var isBodyEmpty = true
    // Bumped when the editor's content height changes, so a view that grows with its text measures again
    public private(set) var bodyLayoutRevision = 0
    public private(set) var documentRevision = 0
    public private(set) var quotedHTML = ""
    public private(set) var quotedText = ""
    public var isQuoteExpanded = false
    public internal(set) var attachments: [DraftAttachmentInfo] = [] {
        didSet { if attachments != oldValue { protectAttachments() } }
    }
    public private(set) var isPlainText = false

    public private(set) var saveState: SaveState = .idle
    public private(set) var sendAt: Date?
    public private(set) var sendCondition: SendLaterCondition = .always
    public private(set) var draftStatus: DraftStatus = .editing
    public private(set) var draftError: String?
    public private(set) var source: DraftSource = .user
    public private(set) var review: DraftReview = .none
    public var notice: Notice?
    // True while another version of this draft exists and the user has not chosen between the two
    public private(set) var offersConflictChoice = false
    public internal(set) var pendingReminder: PendingReminder?
    public private(set) var linkRecipients: [EmailAddress]?
    public private(set) var linkTriedBcc = false
    public var isLinkConfirmationShown = false
    public internal(set) var linkScheduleDate: Date?
    @ObservationIgnored var linkScheduleCondition: SendLaterCondition = .always
    public var sendConfirmation: SendConfirmation?
    public var preSendWarning: PreSendWarning?
    public private(set) var snippetPicker: SnippetPickerModel?
    public internal(set) var mentionPicker: MentionPickerModel?
    @ObservationIgnored let mentionState = MentionState()
    public private(set) var snippetTriggerRange: Range<Int>?
    public private(set) var pendingSnippet: SnippetInsertion?
    public private(set) var snippets: [SnippetInfo] = []
    public var aiPanel: AIComposerModel?
    public internal(set) var instantReply: InstantReplyModel?
    @ObservationIgnored var instantReplyDecided = false
    public internal(set) var offeredReplyTarget: MessageKey?
    public internal(set) var scheduling: SchedulingReplyContext?
    public internal(set) var isAutoDraft = false
    public var pendingQuickReplyPreview: Int?
    public private(set) var pendingReply: PendingReply?
    public private(set) var suggestionInBody: String?

    public var holdsUserText: Bool {
        let text = plainText
        guard !Self.isBlank(text) else { return false }
        if let suggestion = suggestionInBody, ReplySuggestions.same(text, suggestion) { return false }
        return true
    }
    @ObservationIgnored public weak var editor: (any ComposeTextEditing)?
    public internal(set) var formatState = ComposeFormatState()
    @ObservationIgnored public weak var formatter: (any ComposeFormatEditing)?

    @ObservationIgnored let services: ComposeServices
    @ObservationIgnored var linkConfirmed = false
    @ObservationIgnored var placeholdersAcknowledged = false
    @ObservationIgnored var sendConfirmed = false
    @ObservationIgnored var preSendChecked = false
    @ObservationIgnored var unresolvedPlaceholders: [String] = []
    @ObservationIgnored var snippetPhrases: [String] = []
    @ObservationIgnored private var userEdited = false
    public var hasUserEdits: Bool {
        syncBody()
        return userEdited
    }
    // The editor whose typing is not yet in `storedDocument`. Held strongly so no keystroke is lost if the view goes
    // away first; cleared on every sync
    @ObservationIgnored private var pendingBodyEditor: (any ComposeTextEditing)?
    @ObservationIgnored private var bodySyncTask: Task<Void, Never>?
    @ObservationIgnored var fromChosenByUser = false
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var isSaving = false
    @ObservationIgnored private var loading = false
    // The version another device or an agent wrote, kept after this window's text was saved over it
    @ObservationIgnored private var otherVersion: DraftSummary?
    @ObservationIgnored private var storedConflict = false
    @ObservationIgnored private var resolvingConflict = false
    // What the stored draft held when this window last loaded or saved it
    @ObservationIgnored private var savedFields: DraftFields?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var saveChain: Task<Bool, Never>?
    @ObservationIgnored private var observeTask: Task<Void, Never>?
    @ObservationIgnored private var snippetTask: Task<Void, Never>?
    @ObservationIgnored var preparation: Task<Void, Never>?
    @ObservationIgnored var fromResolution: Task<Void, Never>?
    @ObservationIgnored var expectsDraftGone = false { didSet { if expectsDraftGone != oldValue { refreshOpenClaim() } } }
    // Why: closing pokes the send-later scheduler, so the claim stays until the close's last save is stored and a
    // held scheduled send goes out with the final text rather than the copy before it
    @ObservationIgnored var savingOnClose = false { didSet { if savingOnClose != oldValue { refreshOpenClaim() } } }
    // The draft this window has marked open in `services.openDrafts`, so a scheduled send waits while it is edited here
    @ObservationIgnored private var claimedDraft: DraftKey?
    // The stored draft went away while a save was running; the save decides what happens next
    @ObservationIgnored private var goneDuringSave = false
    @ObservationIgnored private var lastRecoveryRecord: DraftRecoveryRecord?
    @ObservationIgnored var resumed = false
    @ObservationIgnored var draftThread: ThreadKey?
    @ObservationIgnored var onDraftGone: (@MainActor (ComposeSession, DraftStatus) -> Void)?
    @ObservationIgnored var quickQuote: String?
    // Why: the store deletes a draft's folder as soon as that draft is sent or discarded, often before this window
    // hears of it, and a Gmail-only part can only be read while the old draft's Gmail copy exists. While this window
    // holds edits, its files and Gmail-only parts are copied into its own folder, so text kept as a new draft keeps
    // every attachment. Copies not taken over by a kept draft are removed when the window goes away
    @ObservationIgnored private var fileCopies: [String: String] = [:]
    @ObservationIgnored private var remoteCopies: [DraftAttachmentInfo: [Int: String]] = [:]
    @ObservationIgnored private var remoteRequested: Set<DraftAttachmentInfo> = []
    @ObservationIgnored private var remoteFetch: Task<Void, Never>?
    @ObservationIgnored private var adoptedCopies: Set<String> = []
    // The draft whose Gmail-only parts the kept new draft still needs; read before its first save
    @ObservationIgnored private var keptFrom: DraftKey?
    // Files the kept draft lost, named in its notice
    @ObservationIgnored private var keptMissing: [String] = []
    // The body already holds the quote and forwarded files, so creating the draft must not add them again
    @ObservationIgnored private var keptAsNewDraft = false
    // How many times this window kept its text as a new draft; a send that sees it change stops, because the message
    // on screen is no longer the one the user pressed Send on
    @ObservationIgnored private(set) var keepCount = 0
    // Files a kept draft lost that no send has stopped for yet, in order, and how many files of each name the draft
    // still had right after the drop; a file of that name attached since counts as attached again
    @ObservationIgnored private var unacknowledgedDrops: [String] = []
    @ObservationIgnored private var dropBaseline: [String: Int] = [:]
    // Why: text kept as a new draft has no draft row until that draft is first stored. Until then it is held in a
    // record of its own under this window's id, with everything needed to store it without this window; the
    // manager stores what a crash, a quit or a failed close left behind at the next launch
    @ObservationIgnored private var keptTextPending = false

    init(account: Account, mode: DraftMode, thread: ThreadKey?, placement: Placement, from: (FromIdentity, FromReason),
         services: ComposeServices) {
        self.account = account
        self.mode = mode
        self.thread = thread
        self.placement = placement
        self.services = services
        self.fromChoices = FromResolver.identities(of: account)
        self.from = from.0
        self.fromReason = from.1
        self.showsSubject = mode == .new || mode == .forward
        let suggest: @Sendable (String) async -> [EmailAddress]
        let data = services.data
        let accountID = account.id
        suggest = { prefix in
            (try? await data.contactSuggestions(accountID, prefix: prefix, limit: RecipientFieldModel.maxSuggestions)) ?? []
        }
        to = RecipientFieldModel(kind: .to, suggest: suggest)
        cc = RecipientFieldModel(kind: .cc, suggest: suggest)
        bcc = RecipientFieldModel(kind: .bcc, suggest: suggest)
        for field in [to, cc, bcc] {
            field.onChange = { [weak self] _ in self?.recipientsChanged() }
        }
        if !services.canPersist { saveState = .localOnly(services.localOnlyReason) }
        services.draftFolders.claim(id.uuidString)
        // Why: claims are known only to this process; a fresh date also keeps another Mail process's sweep away
        services.recovery.markInUse([id.uuidString])
    }

    isolated deinit {
        if let claimedDraft { services.openDrafts.closed(claimedDraft) }
        services.draftFolders.release(id.uuidString)
        remoteFetch?.cancel()
        let unused = Set(fileCopies.values).union(remoteCopies.values.flatMap(\.values)).subtracting(adoptedCopies)
        Self.removeCopies(unused, staging: services.staging)
        bodySyncTask?.cancel()
        saveTask?.cancel()
        observeTask?.cancel()
        snippetTask?.cancel()
        preparation?.cancel()
        fromResolution?.cancel()
    }

    public var title: String {
        let trimmed = subject.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        switch mode {
        case .new: return String(localized: "New message")
        case .reply, .replyAll: return String(localized: "Reply")
        case .forward: return String(localized: "Forward")
        }
    }

    public var canPersist: Bool { services.canPersist }

    public var offersFromPicker: Bool { fromChoices.count > 1 }

    public var isFromNonDefault: Bool {
        guard let standard = FromResolver.defaultIdentity(fromChoices, setting: services.defaultFromSetting(account.id))
        else { return false }
        return standard.email != from.email
    }

    public var showsFromReason: Bool { isFromNonDefault || from.needsVerification }

    public var attachmentBytes: Int { outgoingAttachments.reduce(0) { $0 + $1.size } }

    public var signature: SignatureHTML? {
        guard includesSignature, let html = from.signatureHTML,
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return SignatureHTML(html: html)
    }

    // Plain text only: untrusted Gmail signature HTML is never rendered as HTML
    public var signaturePreview: String? {
        guard let html = from.signatureHTML, !html.isEmpty else { return nil }
        let text = ComposeSerializer.plainText(RichTextDocument(), signature: SignatureHTML(html: html))
        let lines = text.components(separatedBy: "\n").drop { $0.trimmingCharacters(in: .whitespaces).isEmpty || $0 == "-- " }
        let preview = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return preview.isEmpty ? nil : preview
    }

    public func assembledFields() -> DraftFields {
        if isPlainText {
            let ownText = ComposeSerializer.plainText(document, signature: signature)
            return DraftFields(from: from.address, to: to.tokens, cc: cc.tokens, bcc: bcc.tokens, subject: subject,
                               bodyHTML: "", bodyText: QuoteSplit.joinText(own: ownText, quote: quotedText),
                               attachments: Self.plainTextParts(attachments))
        }
        let parts = Set(attachments.compactMap { $0.isInline ? $0.contentID : nil })
        let shown = document.keepingImages(parts)
        let own = ComposeSerializer.html(shown, signature: signature)
        let ownText = ComposeSerializer.plainText(shown, signature: signature)
        return DraftFields(from: from.address, to: to.tokens, cc: cc.tokens, bcc: bcc.tokens, subject: subject,
                           bodyHTML: own + quotedHTML, bodyText: QuoteSplit.joinText(own: ownText, quote: quotedText),
                           attachments: Self.shownParts(attachments,
                                                        shown: InlineParts.referencedContentIDs(inHTML: own + quotedHTML)))
    }

    // Why: an inline part the HTML does not show still travels in multipart/related, and mail apps show it as an
    // attachment, so a picture deleted from the draft (a Gmail-side one included) would still reach the recipient
    public var outgoingAttachments: [DraftAttachmentInfo] {
        if isPlainText { return Self.plainTextParts(attachments) }
        var shown = Set(document.inlineImageIDs.map { InlineParts.normalize($0).lowercased() })
        shown.formUnion(InlineParts.referencedContentIDs(inHTML: quotedHTML))
        if let signature { shown.formUnion(InlineParts.referencedContentIDs(inHTML: signature.html)) }
        return Self.shownParts(attachments, shown: shown)
    }

    // What a plain-text message carries: the files, and the inline parts that came with a forwarded message (a
    // picture added here has no place without HTML)
    static func plainTextParts(_ attachments: [DraftAttachmentInfo]) -> [DraftAttachmentInfo] {
        attachments.filter { !$0.isInline || $0.sourceAttachmentID != nil }
    }

    // Keeps each file and, per shown Content-ID, the first inline part, so every cid: resolves to exactly one part
    static func shownParts(_ attachments: [DraftAttachmentInfo], shown: Set<String>) -> [DraftAttachmentInfo] {
        var kept = Set<String>()
        return attachments.filter { attachment in
            guard attachment.isInline, let contentID = attachment.contentID else { return true }
            let id = InlineParts.normalize(contentID).lowercased()
            return shown.contains(id) && kept.insert(id).inserted
        }
    }

    public var plainText: String { ComposeSerializer.plainText(document, signature: nil) }

    public var allRecipients: [EmailAddress] { to.tokens + cc.tokens + bcc.tokens }

    public var recipientSummary: String? {
        allRecipients.isEmpty ? nil : ComposeManager.recipientSummary(allRecipients)
    }

    @discardableResult
    func insertSuggestedReply(_ text: String) -> Bool {
        let previous = suggestionInBody
        if let editor, editor.isOnScreen {
            let current = editor.editorText
            let replaces = Self.isBlank(current) || previous.map { ReplySuggestions.same(current, $0) } == true
            let caret = min(editor.editorSelection.upperBound, editor.fullRange.upperBound)
            let target = replaces ? editor.fullRange : caret..<caret
            if editor.replaceText(in: target, with: text) {
                editor.placeCaret(at: target.lowerBound + (text as NSString).length)
                editor.focusEditor()
                suggestionInBody = replaces ? text : nil
                return replaces
            }
        }
        let replaces = Self.isBlank(plainText) || previous.map { ReplySuggestions.same(plainText, $0) } == true
        let base = replaces ? RichTextDocument() : document
        let lines: [RichTextDocument.Block] = text.components(separatedBy: "\n").map {
            .paragraph($0.isEmpty ? [] : [.text($0, [])])
        }
        document = RichTextDocument(blocks: base.blocks + lines)
        documentRevision += 1
        pendingReply = PendingReply(base: base, insertion: replaces ? text : "\n" + text, replacesAll: replaces,
                                    revision: documentRevision)
        instantReply?.bodyDidChange()
        edited()
        suggestionInBody = replaces ? text : nil
        return replaces
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func pendingReplyApplied(_ reply: PendingReply) {
        if pendingReply == reply { pendingReply = nil }
    }

    public func updateBody(_ new: RichTextDocument) {
        dropPendingBody()
        guard new != storedDocument else { return }
        storedDocument = new
        refreshBodyEmptiness(from: editor)
        if let suggestion = suggestionInBody, !ReplySuggestions.same(plainText, suggestion) { suggestionInBody = nil }
        instantReply?.bodyDidChange()
        edited()
    }

    /// The editor's text changed. Nothing is converted here: the body is read from `editor` when something needs it,
    /// or shortly after typing pauses.
    public func bodyEdited(in editor: any ComposeTextEditing) {
        pendingBodyEditor = editor
        refreshBodyEmptiness(from: editor)
        instantReply?.bodyDidChange()
        protectAttachments()
        scheduleBodySync()
    }

    /// The editor shows `document` again after loading it.
    public func editorReloaded(_ editor: any ComposeTextEditing) {
        refreshBodyEmptiness(from: editor)
    }

    /// Brings `document` up to date with what was typed. Cheap when nothing is pending.
    public func syncBody() {
        guard let editor = pendingBodyEditor else { return }
        dropPendingBody()
        guard let new = editor.editorDocument, new != storedDocument else { return }
        storedDocument = new
        if let suggestion = suggestionInBody, !ReplySuggestions.same(plainText, suggestion) { suggestionInBody = nil }
        edited()
    }

    public func bodyLayoutChanged() { bodyLayoutRevision += 1 }

    private func dropPendingBody() {
        pendingBodyEditor = nil
        bodySyncTask?.cancel()
        bodySyncTask = nil
    }

    private func scheduleBodySync() {
        bodySyncTask?.cancel()
        let delay = services.timing.bodySyncDelay
        bodySyncTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.syncBody()
        }
    }

    private func refreshBodyEmptiness(from editor: (any ComposeTextEditing)?) {
        let empty = editor?.editorIsEmpty ?? ComposeSerializer.plainText(storedDocument, signature: nil).isEmpty
        if empty != isBodyEmpty { isBodyEmpty = empty }
    }

    public func chooseFrom(_ identity: FromIdentity) {
        isFromPickerOpen = false
        guard fromChoices.contains(identity) else { return }
        fromChosenByUser = true
        guard identity != from else { return }
        from = identity
        fromReason = .chosen
        edited()
        if let thread { services.rememberFrom(identity.email, thread) }
    }

    public func requestFocus() { focusRequest += 1 }

    public func clearPendingReminder() { pendingReminder = nil }

    func setReplyTarget(_ message: MessageKey?) {
        guard let message else { return }
        replyTo = message
        replyToGmailMessageID = message.gmailMessageID
    }

    public func setPlainText(_ on: Bool) {
        guard on != isPlainText else { return }
        isPlainText = on
        if on {
            document = Self.plainDocument(ComposeSerializer.plainText(document, signature: nil))
            documentRevision += 1
        }
        edited()
    }

    static func plainDocument(_ text: String) -> RichTextDocument {
        RichTextDocument(blocks: text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map {
            .paragraph($0.isEmpty ? [] : [.text($0, [])])
        })
    }

    public func showCc() { showsCc = true }
    public func showBcc() { showsBcc = true }

    public func attach(_ files: [URL], countsAsEdit: Bool = true) {
        var added: [DraftAttachmentInfo] = []
        var failed = 0
        let folder = draftKey?.rawValue ?? id.uuidString
        for file in files {
            if let staged = try? services.staging.stage(file, draft: folder) { added.append(staged) } else { failed += 1 }
        }
        if !added.isEmpty {
            attachments += added
            if countsAsEdit { edited() } else { dirty = true }
        }
        if failed > 0 {
            notice = Notice(.error, failed == 1 ? String(localized: "Couldn't attach one file.")
                                                : String(localized: "Couldn't attach \(failed) files."))
        } else if attachmentBytes > AttachmentLimits.maxTotalBytes {
            notice = Self.tooLargeNotice
        }
    }

    @discardableResult
    func addOriginalAttachments(_ files: [AttachmentInfo]) -> Int {
        let present = Set(attachments.compactMap(\.sourceAttachmentID))
        let added = files.filter { !present.contains($0.id) }.map {
            DraftAttachmentInfo(sourceAttachmentID: $0.id, filename: $0.filename, mimeType: $0.mimeType, size: $0.size)
        }
        guard !added.isEmpty else { return 0 }
        attachments += added
        edited()
        if attachmentBytes > AttachmentLimits.maxTotalBytes { notice = Self.tooLargeNotice }
        return added.count
    }

    public func removeAttachment(_ attachment: DraftAttachmentInfo) {
        guard let index = attachments.firstIndex(of: attachment) else { return }
        attachments.remove(at: index)
        edited()
    }

    static let tooLargeNotice = Notice(.error, String(localized: "Attachments are over 25 MB. Gmail can't send them; remove some first."))

    public var snippetShortcuts: Set<String> { Set(snippets.compactMap { $0.shortcut?.lowercased() }) }

    public func openSnippetPicker(replacing range: Range<Int>? = nil, query: String = "") {
        snippetTriggerRange = range
        snippetPicker = SnippetPickerModel(snippets: snippets, query: query, onChoose: { [weak self] snippet in
            self?.insertChosenSnippet(snippet)
        }, onClose: { [weak self] in
            self?.snippetPicker = nil
            self?.snippetTriggerRange = nil
        })
    }

    public func updateSnippetTrigger(_ pending: (range: Range<Int>, query: String)?) {
        guard let picker = snippetPicker, snippetTriggerRange != nil else { return }
        guard let pending else {
            picker.close()
            return
        }
        snippetTriggerRange = pending.range
        if picker.query != pending.query { picker.query = pending.query }
    }

    public func closeSnippetPicker() { snippetPicker?.close() }

    public func expansion(forShortcut shortcut: String, replacing range: Range<Int>) -> SnippetInsertion? {
        guard let snippet = snippets.first(where: { $0.shortcut?.lowercased() == shortcut.lowercased() }) else { return nil }
        return insertion(snippet, range: range)
    }

    func insertChosenSnippet(_ snippet: SnippetInfo) {
        let range = snippetTriggerRange
        snippetPicker = nil
        snippetTriggerRange = nil
        pendingSnippet = insertion(snippet, range: range)
    }

    func insertion(_ snippet: SnippetInfo, range: Range<Int>?) -> SnippetInsertion {
        SnippetInsertion(snippet: snippet, document: ComposeSerializer.importHTML(snippet.bodyHTML), range: range,
                         context: snippetContext(snippet))
    }

    public func snippetContext(_ snippet: SnippetInfo? = nil) -> SnippetContext {
        SnippetContext(recipient: to.tokens.first, myName: from.name ?? account.displayName, now: services.timing.now(),
                       calendar: services.calendar, locale: services.locale)
    }

    public func didInsertSnippet(_ insertion: SnippetInsertion, unresolved: [String]) {
        if pendingSnippet?.id == insertion.id { pendingSnippet = nil }
        unresolvedPlaceholders += unresolved
        snippetPhrases += SnippetExpander.phrases(in: ComposeSerializer.plainText(insertion.document, signature: nil))
        placeholdersAcknowledged = false
        if let subjectTemplate = insertion.snippet.subject, subject.trimmingCharacters(in: .whitespaces).isEmpty {
            subject = SnippetExpander.expand(subjectTemplate, variables: insertion.snippet.variables,
                                             context: insertion.context).text
            if mode != .new { showsSubject = true }
        }
        applySnippetRecipientsAndFiles(insertion.snippet)
        services.recordSnippetUse(insertion.snippet.id)
    }

    @discardableResult
    func applySnippetRecipientsAndFiles(_ snippet: SnippetInfo) -> Int {
        var present = Set(allRecipients.map { $0.email.lowercased() })
        for (field, extra) in [(to, snippet.to), (cc, snippet.cc), (bcc, snippet.bcc)] {
            var added: [EmailAddress] = []
            for address in extra {
                let email = address.email.trimmingCharacters(in: .whitespaces)
                guard !email.isEmpty, present.insert(email.lowercased()).inserted else { continue }
                added.append(EmailAddress(name: address.name, email: email))
            }
            guard !added.isEmpty else { continue }
            field.setTokens(field.tokens + added, notify: true)
            if field === cc { showsCc = true }
            if field === bcc { showsBcc = true }
        }
        let wanted = snippet.attachments.filter { file in
            !attachments.contains { $0.filename == file.filename && $0.size == file.size }
        }
        let files = wanted.compactMap(\.fileURL)
        if !files.isEmpty { attach(files) }
        let missing = wanted.count - files.count
        if missing > 0 {
            notice = Notice(.error, missing == 1 ? String(localized: "One of the snippet's files isn't on \(DeviceWording.thisDevice).")
                                                 : String(localized: "\(missing) of the snippet's files aren't on \(DeviceWording.thisDevice)."))
        }
        return missing
    }

    public var unfilledPlaceholders: [String] {
        let text = subject + "\n" + plainText
        var found = SnippetExpander.unfilledPlaceholders(in: text)
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).map(String.init))
        for name in unresolvedPlaceholders where words.contains(name.lowercased()) && !found.contains(name) {
            found.append(name)
        }
        for phrase in snippetPhrases where text.contains("{\(phrase)}") && !found.contains(phrase) {
            found.append(phrase)
        }
        return found
    }

    func applyLink(to: [EmailAddress], cc: [EmailAddress], subject: String?, body: String?, triedBcc: Bool) {
        loading = true
        self.to.setTokens(to)
        self.cc.setTokens(cc)
        showsCc = !cc.isEmpty
        if let subject { self.subject = subject }
        if let body, !body.isEmpty {
            document = RichTextDocument(blocks: body.components(separatedBy: "\n").map {
                .paragraph($0.isEmpty ? [] : [.text($0, [])])
            })
            documentRevision += 1
        }
        loading = false
        let added = to + cc
        linkRecipients = added.isEmpty ? nil : added
        linkTriedBcc = triedBcc
        dirty = true
    }

    public var linkBanner: String? {
        guard let linkRecipients else { return nil }
        let list = linkRecipients.map(\.email).joined(separator: ", ")
        return String(localized: "Opened from a link. It added these recipients: \(list). Check them before sending.")
    }

    public func confirmLinkRecipients() {
        linkConfirmed = true
        isLinkConfirmationShown = false
    }

    public func editLinkRecipients() {
        isLinkConfirmationShown = false
        linkScheduleDate = nil
    }

    public func cancelSendConfirmation() {
        sendConfirmation = nil
        sendConfirmed = false
    }

    private func recipientsChanged() {
        if sendConfirmation != nil { cancelSendConfirmation() }
        if linkRecipients != nil {
            linkRecipients = nil
            linkConfirmed = true
            isLinkConfirmationShown = false
            linkScheduleDate = nil
        }
        if notice?.kind != .info { notice = nil }
        edited()
    }

    func edited() {
        guard !loading else { return }
        userEdited = true
        dirty = true
        if notice?.kind == .warning { notice = nil }
        protectAttachments()
        scheduleSave()
    }

    private func scheduleSave() {
        guard canPersist else { return }
        guard isOpen, !isPreparing else { return }
        saveTask?.cancel()
        let timing = services.timing
        saveTask = Task { [weak self] in
            try? await timing.sleep(timing.autosaveDelay)
            guard !Task.isCancelled else { return }
            _ = await self?.save()
        }
    }

    @discardableResult
    public func save(force: Bool = false) async -> Bool {
        saveTask?.cancel()
        saveTask = nil
        let previous = saveChain
        let task = Task { [weak self] () -> Bool in
            _ = await previous?.value
            guard let self else { return false }
            return await self.performSave(force: force)
        }
        saveChain = task
        return await task.value
    }

    public func settle() async {
        syncBody()
        await preparation?.value
        await fromResolution?.value
        if let saveTask { await saveTask.value }
        _ = await saveChain?.value
        await remoteFetch?.value
    }

    // How many times a save that met a newer stored version is tried again before it waits for the next change
    static let conflictRetries = 2

    private func performSave(force: Bool, conflictRetry: Int = 0) async -> Bool {
        guard canPersist, let commands = services.commands else { return false }
        await preparation?.value
        if let gone = keptFrom {
            keptFrom = nil
            await takeOverGmailParts(from: gone)
        }
        syncBody()
        if draftKey != nil, !dirty { return true }
        if draftKey == nil, !userEdited, mode == .new, !force { return true }
        let fields = assembledFields()
        // Why: the recovery record must hold what this save stores; typing during the save is not in it yet
        let saved = (document: document, quotedText: quotedText, includesSignature: includesSignature)
        let target = draftKey
        dirty = false
        saveState = .saving
        isSaving = true
        defer { isSaving = false }
        do {
            if let key = target {
                version = try await commands.updateDraft(key, fields, expectedVersion: version)
                savedFields = fields
            } else {
                let created = try await commands.createDraft(DraftInput(account: account.id, mode: mode, replyTo: replyTo,
                                                                         content: fields,
                                                                         carriesQuote: keptAsNewDraft,
                                                                         replyToGmailMessageID: replyToGmailMessageID))
                draftKey = created.key
                version = created.version
                savedFields = fields
                // The kept text is in a draft row now, so its own record can go
                if keptTextPending {
                    keptTextPending = false
                    services.recovery.remove(keptTextKey)
                }
                services.draftOpened(created.key)
                startObserving(created.key)
            }
            if let key = draftKey, let version {
                writeRecovery(DraftRecoveryRecord(draftID: key.rawValue, version: version, document: saved.document,
                                                  quotedText: saved.quotedText, includeSignature: saved.includesSignature))
            }
            // Typing during the save counts as unsaved
            syncBody()
            if goneDuringSave, let key = draftKey {
                goneDuringSave = false
                // The stored draft was sent or deleted right after this save
                if isOpen, !expectsDraftGone {
                    if dirty {
                        keepEditsAsNewDraft(leaving: key, sent: draftStatus == .sending || draftStatus == .sent)
                        return await performSave(force: force)
                    }
                    onDraftGone?(self, draftStatus)
                    return true
                }
            }
            saveState = dirty ? .saving : .saved
            if dirty { scheduleSave() }
            return !dirty
        } catch MailPortError.conflict {
            return await saveAfterConflict(force: force, retry: conflictRetry)
        } catch MailPortError.notFound where target != nil {
            return await saveAfterConflict(force: force, retry: conflictRetry)
        } catch {
            dirty = true
            keepKeptTextRecoverable()
            saveState = .failed(String(localized: "Couldn't save the draft"))
            return false
        }
    }

    /// A kept draft that is not stored yet: its text goes into a record of its own, so closing the window, quitting
    /// or a crash never loses it. The next launch stores it as a draft.
    private func keepKeptTextRecoverable() {
        guard draftKey == nil, keptTextPending else { return }
        let kept = KeptDraftText(account: account.id, accountEmail: account.email, mode: mode, replyTo: replyTo,
                                 replyToGmailMessageID: replyToGmailMessageID, fields: assembledFields())
        writeRecovery(DraftRecoveryRecord(draftID: keptTextKey.rawValue, version: 0, document: document,
                                          quotedText: quotedText, includeSignature: includesSignature, kept: kept))
    }

    // Where this window's kept text waits for its draft: its own id, which no draft row has
    var keptTextKey: DraftKey { DraftKey(id.uuidString) }

    /// Discarded before the kept text was stored: its record goes too, so discarded text is not stored later.
    func dropKeptText() {
        guard keptTextPending else { return }
        keptTextPending = false
        lastRecoveryRecord = nil
        services.recovery.remove(keptTextKey)
    }

    // Why: the stored draft moved on while this window had unsaved changes. What is typed here is never replaced by the
    // stored copy: it is saved over a newer version, or kept as a new draft if the stored one was sent or deleted
    private func saveAfterConflict(force: Bool, retry: Int) async -> Bool {
        dirty = true
        guard let key = draftKey else {
            keepKeptTextRecoverable()
            saveState = .failed(String(localized: "Couldn't save the draft"))
            return false
        }
        let row = await services.draftRow(key)
        // A newer stored state already moved this window to another draft
        guard draftKey == key else { return false }
        guard let row, [.editing, .scheduled, .failed].contains(row.status) else {
            goneDuringSave = false
            guard !expectsDraftGone else {
                // This window sent or discarded the draft itself; nothing is written over it
                saveState = .saved
                return false
            }
            keepEditsAsNewDraft(leaving: key, sent: row?.status == .sending || row?.status == .sent)
            return await performSave(force: force)
        }
        if row.version != version {
            version = row.version
            apply(row: row)
            // A version that moved without new content (a schedule, a review state) leaves nothing to choose
            if row.fields != savedFields {
                otherVersion = row
                refreshConflictChoice()
            }
            if retry < Self.conflictRetries { return await performSave(force: force, conflictRetry: retry + 1) }
        }
        // Still refused: the text stays here, unsaved, and the next change tries again
        if let version {
            writeRecovery(DraftRecoveryRecord(draftID: key.rawValue, version: version, document: document,
                                              quotedText: quotedText, includeSignature: includesSignature))
        }
        saveState = .failed(String(localized: "Couldn't save the draft"))
        notice = Notice(.warning, String(localized: "This draft keeps changing somewhere else. Your text is kept here and saves with your next change."))
        return false
    }

    /// The stored draft was sent or deleted while this window held changes it had not stored. The changes stay here as
    /// a new draft, so nothing typed is lost and a half-edited message is never reported as the one that went out.
    private func keepEditsAsNewDraft(leaving gone: DraftKey, sent: Bool) {
        guard draftKey == gone else { return }
        goneDuringSave = false
        observeTask?.cancel()
        observeTask = nil
        // The kept text's own record is removed once the kept draft is stored, not before
        keptTextPending = true
        lastRecoveryRecord = nil
        draftKey = nil
        version = nil
        savedFields = nil
        otherVersion = nil
        storedConflict = false
        refreshConflictChoice()
        sendAt = nil
        sendCondition = .always
        draftStatus = .editing
        draftError = nil
        source = .user
        review = .none
        userEdited = true
        dirty = true
        keptAsNewDraft = true
        keepCount += 1
        keptMissing = takeOverFiles()
        noteDrops(keptMissing)
        keptFrom = attachments.contains(where: Self.isGmailOnly) ? gone : nil
        notice = Notice(.info, sent
            ? String(localized: "This message went out before your latest changes. They're kept here as a new draft.")
            : String(localized: "This draft was sent or deleted somewhere else. Your changes are kept here as a new draft."))
        if !keptMissing.isEmpty { notice = Self.missingFilesNotice(keptMissing) }
        // Written before the gone draft's record goes, on the same queue, so the text is always in one of them
        keepKeptTextRecoverable()
        services.recovery.remove(gone)
    }

    /// Names the attachments a kept draft lost that no send has stopped for yet, once: the send that gets this notice
    /// stops, and the next one goes ahead without them. Files attached again since are left out.
    func takeDroppedAttachmentsNotice(scheduling: Bool) -> Notice? {
        var names: [String] = []
        var seen = Set<String>()
        for name in unacknowledgedDrops where seen.insert(name).inserted {
            let dropped = unacknowledgedDrops.filter { $0 == name }.count
            let attachedAgain = max(0, attachments.filter { $0.filename == name }.count - (dropBaseline[name] ?? 0))
            names += Array(repeating: name, count: max(0, dropped - attachedAgain))
        }
        unacknowledgedDrops = []
        dropBaseline = [:]
        guard !names.isEmpty else { return nil }
        let list = names.joined(separator: ", ")
        return Notice(.error, scheduling
            ? String(localized: "Not scheduled. These attachments couldn't be kept: \(list). Attach them again, or schedule again to send without them.")
            : String(localized: "Not sent. These attachments couldn't be kept: \(list). Attach them again, or press ⌘↵ again to send without them."))
    }

    private func noteDrops(_ names: [String]) {
        unacknowledgedDrops += names
        for name in Set(names) { dropBaseline[name] = attachments.filter { $0.filename == name }.count }
    }

    static func missingFilesNotice(_ names: [String]) -> Notice {
        let list = names.joined(separator: ", ")
        return Notice(.error, String(localized: "Your changes are kept here as a new draft, but these attachments couldn't be kept: \(list). Attach them again before sending."))
    }

    static func isGmailOnly(_ attachment: DraftAttachmentInfo) -> Bool {
        attachment.localPath == nil && attachment.sourceAttachmentID == nil
    }

    private func isInOwnFolder(_ file: URL) -> Bool {
        file.deletingLastPathComponent().lastPathComponent == id.uuidString
    }

    /// Copies the stored draft's files and Gmail-only parts into this window's folder while it holds edits.
    private func protectAttachments() {
        guard canPersist, draftKey != nil, userEdited || dirty || pendingBodyEditor != nil else { return }
        for attachment in attachments {
            guard let path = attachment.localPath, fileCopies[path] == nil,
                  let file = services.staging.fileURL(forLocalPath: path), !isInOwnFolder(file),
                  let copy = try? services.staging.stage(file, draft: id.uuidString).localPath else { continue }
            fileCopies[path] = copy
        }
        let wanted = attachments.filter { Self.isGmailOnly($0) && !remoteRequested.contains($0) }
        guard !wanted.isEmpty, remoteFetch == nil, let key = draftKey, let commands = services.commands else { return }
        remoteRequested.formUnion(wanted)
        remoteFetch = Task { [weak self] in
            let parts = (try? await commands.draftRemoteAttachments(key)) ?? []
            guard let self else { return }
            self.remoteFetch = nil
            self.storeRemoteCopies(parts)
        }
    }

    private func storeRemoteCopies(_ parts: [RemoteDraftAttachment]) {
        var ordinals: [DraftAttachmentInfo: Int] = [:]
        for part in parts {
            let ordinal = ordinals[part.attachment, default: 0]
            ordinals[part.attachment] = ordinal + 1
            guard remoteCopies[part.attachment]?[ordinal] == nil, let data = part.data,
                  let copy = stageBytes(data, filename: part.attachment.filename) else { continue }
            remoteCopies[part.attachment, default: [:]][ordinal] = copy
        }
    }

    private func stageBytes(_ data: Data, filename: String) -> String? {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        let name = DirectoryAttachmentStaging.safeName(filename)
        do {
            try fm.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = temp.appendingPathComponent(name)
            try data.write(to: file)
            return try services.staging.stage(file, draft: id.uuidString).localPath
        } catch {
            return nil
        }
    }

    // The first copy of this Gmail-only part that no kept draft has taken yet
    private func takeRemoteCopy(_ attachment: DraftAttachmentInfo) -> String? {
        guard let copies = remoteCopies[attachment] else { return nil }
        let copy = copies.sorted { $0.key < $1.key }.map(\.value).first { !adoptedCopies.contains($0) }
        if let copy { adoptedCopies.insert(copy) }
        return copy
    }

    /// Points every file at a copy in this window's folder, which the old draft's send or discard does not delete.
    /// Returns the names of files that are gone with no copy; they are dropped rather than kept as chips that can't be
    /// sent.
    private func takeOverFiles() -> [String] {
        var missing: [String] = []
        var kept: [DraftAttachmentInfo] = []
        for attachment in attachments {
            var moved = attachment
            if let path = attachment.localPath {
                guard let file = services.staging.fileURL(forLocalPath: path), !isInOwnFolder(file) else {
                    kept.append(attachment)
                    continue
                }
                let copy = fileCopies[path] ?? (try? services.staging.stage(file, draft: id.uuidString).localPath)
                guard let copy else {
                    // Why: kept while the window closes, nobody would see the notice; the stale reference makes any
                    // later send of the kept draft fail and name the file instead of going out without it
                    if savingOnClose {
                        kept.append(attachment)
                    } else {
                        missing.append(attachment.filename)
                    }
                    continue
                }
                adoptedCopies.insert(copy)
                moved.localPath = copy
            } else if Self.isGmailOnly(attachment), let copy = takeRemoteCopy(attachment) {
                moved.localPath = copy
            }
            kept.append(moved)
        }
        attachments = kept
        return missing
    }

    /// Gives the kept draft the Gmail-only parts it has no copy of yet, read from the old draft while Gmail may still
    /// hold them. A part that can't be read is dropped and named, so nothing is sent silently without it.
    private func takeOverGmailParts(from gone: DraftKey) async {
        await remoteFetch?.value
        if attachments.contains(where: Self.isGmailOnly), let commands = services.commands,
           let parts = try? await commands.draftRemoteAttachments(gone) {
            storeRemoteCopies(parts)
        }
        var missing = keptMissing
        let kept = attachments.compactMap { attachment -> DraftAttachmentInfo? in
            guard Self.isGmailOnly(attachment) else { return attachment }
            guard let copy = takeRemoteCopy(attachment) else {
                // As in `takeOverFiles`: closing, the part stays and a later send fails naming it
                if savingOnClose { return attachment }
                missing.append(attachment.filename)
                return nil
            }
            var moved = attachment
            moved.localPath = copy
            return moved
        }
        if kept != attachments { attachments = kept }
        if missing.count > keptMissing.count {
            noteDrops(Array(missing.dropFirst(keptMissing.count)))
            notice = Self.missingFilesNotice(missing)
        }
        keptMissing = []
    }

    private static func removeCopies(_ paths: Set<String>, staging: any AttachmentStaging) {
        var folders = Set<URL>()
        for path in paths {
            guard let file = staging.fileURL(forLocalPath: path) else { continue }
            try? FileManager.default.removeItem(at: file)
            folders.insert(file.deletingLastPathComponent())
        }
        // rmdir only removes an empty folder, so files staged for a new message stay
        for folder in folders { _ = rmdir(folder.path) }
    }

    private func writeRecovery(_ record: DraftRecoveryRecord) {
        guard record != lastRecoveryRecord else { return }
        lastRecoveryRecord = record
        services.recovery.save(record)
    }

    private func refreshOpenClaim() {
        let wanted = (isOpen || savingOnClose) && !expectsDraftGone ? draftKey : nil
        guard wanted != claimedDraft else { return }
        if let claimedDraft { services.openDrafts.closed(claimedDraft) }
        claimedDraft = wanted
        if let wanted { services.openDrafts.opened(wanted) }
    }

    func load(from row: DraftSummary, recovered: DraftRecoveryRecord?) {
        loading = true
        defer { loading = false }
        draftKey = row.id
        version = row.version
        savedFields = row.fields
        if let original = row.replyToGmailMessageID { replyToGmailMessageID = original }
        to.setTokens(row.fields.to)
        cc.setTokens(row.fields.cc)
        bcc.setTokens(row.fields.bcc)
        showsCc = showsCc || !row.fields.cc.isEmpty
        showsBcc = showsBcc || !row.fields.bcc.isEmpty
        subject = row.fields.subject
        if !fromChosenByUser, let rowFrom = row.fields.from?.email,
           let identity = fromChoices.first(where: { $0.email == rowFrom.lowercased() }), identity != from {
            from = identity
            fromReason = .draft
        }
        attachments = row.fields.attachments
        if row.fields.bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let text = row.fields.bodyText, !text.isEmpty {
            isPlainText = true
            quotedHTML = ""
            if let recovered {
                document = recovered.document
                quotedText = recovered.quotedText
                includesSignature = recovered.includeSignature
            } else {
                document = Self.plainDocument(text)
                quotedText = ""
                includesSignature = false
            }
            documentRevision += 1
            apply(row: row)
            dirty = recovered != nil && recoveredTextDiffers(from: row)
            protectAttachments()
            saveState = canPersist ? .saved : saveState
            return
        }
        let split = QuoteSplit.splitHTML(row.fields.bodyHTML)
        quotedHTML = split.quote
        let imported = ComposeSerializer.importHTML(split.own)
        if let recovered {
            document = recovered.document
            quotedText = recovered.quotedText
            includesSignature = recovered.includeSignature
        } else {
            document = imported
            if let html = from.signatureHTML, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !split.own.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                includesSignature = split.own.contains("gmail_signature")
            }
            quotedText = QuoteSplit.splitText(row.fields.bodyText, quoteHTML: split.quote,
                                              ownText: ComposeSerializer.plainText(imported, signature: signature))
        }
        documentRevision += 1
        apply(row: row)
        dirty = recovered != nil && recoveredTextDiffers(from: row)
        protectAttachments()
        saveState = canPersist ? .saved : saveState
    }

    // Why: a recovery record can hold typing the stored row never got. Shown but not saved, it would be left out of
    // the next send; a body that differs from the row counts as unsaved so the send writes it first
    private func recoveredTextDiffers(from row: DraftSummary) -> Bool {
        func words(_ text: String?) -> [Substring] { (text ?? "").split(whereSeparator: \.isWhitespace) }
        return words(assembledFields().bodyText) != words(row.fields.bodyText)
    }

    func apply(row: DraftSummary) {
        sendAt = row.sendAt
        sendCondition = row.sendCondition
        draftStatus = row.status
        draftError = row.lastError
        source = row.source
        review = row.review
        if let filed = row.thread { draftThread = filed }
    }

    func startObserving(_ key: DraftKey) {
        observeTask?.cancel()
        let data = services.data
        observeTask = Task { [weak self] in
            do {
                for try await row in data.draft(key) {
                    guard !Task.isCancelled, let self else { return }
                    self.observed(row)
                }
            } catch {}
        }
    }

    private func observed(_ row: DraftSummary?) {
        // Typing not yet read from the editor still counts as unsaved, so a newer stored version never replaces it
        syncBody()
        guard let row else {
            guard isOpen, !expectsDraftGone else { return }
            if isSaving {
                goneDuringSave = true
                return
            }
            if dirty, let key = draftKey {
                keepEditsAsNewDraft(leaving: key, sent: draftStatus == .sending || draftStatus == .sent)
                scheduleSave()
                return
            }
            onDraftGone?(self, draftStatus)
            return
        }
        // Why: the draft is going out (a scheduled send) while this window holds changes it has not stored
        if row.status == .sending || row.status == .sent, isOpen, !expectsDraftGone, dirty, !isSaving {
            keepEditsAsNewDraft(leaving: row.id, sent: true)
            scheduleSave()
            return
        }
        apply(row: row)
        if !resolvingConflict, row.hasRemoteConflict != storedConflict {
            storedConflict = row.hasRemoteConflict
            refreshConflictChoice()
        }
        if let version, row.version == version { savedFields = row.fields }
        if let version, row.version > version, !dirty, !isSaving {
            // Why: reloading the same content would only move the caret
            if row.fields == savedFields { self.version = row.version } else { load(from: row, recovered: nil) }
        }
    }

    private func refreshConflictChoice() {
        let offers = otherVersion != nil || storedConflict
        if offers != offersConflictChoice { offersConflictChoice = offers }
    }

    public static var conflictText: String { String(localized: "This draft also changed somewhere else.") }

    /// Keeps this window's text. The other version is dropped.
    public func keepMine() async {
        guard offersConflictChoice else { return }
        let stored = storedConflict
        otherVersion = nil
        storedConflict = false
        refreshConflictChoice()
        if stored, let key = draftKey, let commands = services.commands {
            resolvingConflict = true
            defer { resolvingConflict = false }
            do {
                try await commands.resolveDraftConflict(key, .keepLocal)
            } catch {
                storedConflict = true
                refreshConflictChoice()
                notice = Notice(.error, String(localized: "Couldn't keep this version. Try again."))
                return
            }
        }
        // Text a refused save left unsaved is written now that it is chosen
        if dirty { await save() }
    }

    /// Replaces this window's text with the other version and saves it.
    public func takeTheirs() async {
        guard offersConflictChoice, let key = draftKey, let commands = services.commands else { return }
        saveTask?.cancel()
        saveTask = nil
        _ = await saveChain?.value
        if let theirs = otherVersion {
            otherVersion = nil
            refreshConflictChoice()
            let current = version
            load(from: theirs, recovered: nil)
            version = current
            if let fresh = await services.draftRow(key) {
                version = fresh.version
                apply(row: fresh)
            }
            userEdited = true
            dirty = true
            await save()
            return
        }
        resolvingConflict = true
        defer { resolvingConflict = false }
        do {
            try await commands.resolveDraftConflict(key, .takeRemote)
            storedConflict = false
            refreshConflictChoice()
            if let row = await services.draftRow(key) { load(from: row, recovered: nil) }
        } catch {
            notice = Notice(.error, String(localized: "Couldn't load the other version. Try again."))
        }
    }

    func observeSnippets() {
        let data = services.data
        let account = self.account.id
        snippetTask?.cancel()
        snippetTask = Task { [weak self] in
            do {
                for try await list in data.snippets(account) {
                    guard !Task.isCancelled, let self else { return }
                    self.snippets = list
                    self.snippetPicker?.update(snippets: list)
                }
            } catch {}
        }
    }

    func prepareReply(original: MessageSummary?, subjectHint: String) async {
        setReplyTarget(original?.id)
        guard canPersist, let commands = services.commands, let original else {
            if let original, let fields = try? await services.data.draftSkeleton(
                DraftInput(account: account.id, mode: mode, replyTo: original.id)) {
                isPreparing = false
                applyLocalSkeleton(fields)
                return
            }
            isPreparing = false
            loading = true
            subject = Self.prefixed(subjectHint, mode: mode)
            loading = false
            if !canPersist {
                notice = Notice(.info, String(localized: "Drafts can't be saved here: recipients and the quoted message aren't filled in, and this reply can't be saved or sent."))
            }
            return
        }
        isPreparing = true
        saveState = .saving
        let input = DraftInput(account: account.id, mode: mode, replyTo: original.id,
                               content: DraftFields(from: from.address))
        do {
            let created = try await commands.createDraft(input)
            services.draftOpened(created.key)
            let row = await services.draftRow(created.key)
            isPreparing = false
            if let row {
                mergeSkeleton(row)
            } else {
                draftKey = created.key
                version = created.version
            }
            guard isOpen else { return }
            startObserving(created.key)
            services.draftOpened(created.key)
            syncBody()
            if dirty { scheduleSave() }
        } catch {
            isPreparing = false
            saveState = .failed(String(localized: "Couldn't start the reply"))
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            notice = Notice(.error, String(localized: "Couldn't start the reply. \(detail)"))
        }
    }

    private func mergeSkeleton(_ row: DraftSummary) {
        let typed = document
        let typedSubject = subject
        let typedTo = to.tokens, typedCc = cc.tokens, typedBcc = bcc.tokens
        let typedAttachments = attachments
        let wasDirty = dirty
        load(from: row, recovered: nil)
        applyQuickQuote()
        let added = typedAttachments.filter { !attachments.contains($0) }
        if !added.isEmpty {
            attachments += added
            dirty = true
        }
        if wasDirty {
            loading = true
            if typed != RichTextDocument() { document = typed; documentRevision += 1 }
            if !typedSubject.isEmpty { subject = typedSubject }
            if !typedTo.isEmpty { to.setTokens(row.fields.to + typedTo.filter { !row.fields.to.contains($0) }) }
            if !typedCc.isEmpty { cc.setTokens(row.fields.cc + typedCc.filter { !row.fields.cc.contains($0) }) }
            if !typedBcc.isEmpty { bcc.setTokens(typedBcc) }
            loading = false
            dirty = true
        }
    }

    private func applyLocalSkeleton(_ fields: DraftFields) {
        loading = true
        defer { loading = false }
        to.setTokens(fields.to + to.tokens.filter { !fields.to.contains($0) })
        cc.setTokens(fields.cc + cc.tokens.filter { !fields.cc.contains($0) })
        showsCc = showsCc || !cc.tokens.isEmpty
        if subject.trimmingCharacters(in: .whitespaces).isEmpty { subject = fields.subject }
        if attachments.isEmpty { attachments = fields.attachments }
        let split = QuoteSplit.splitHTML(fields.bodyHTML)
        quotedHTML = split.quote
        quotedText = QuoteSplit.splitText(fields.bodyText, quoteHTML: split.quote,
                                          ownText: ComposeSerializer.plainText(ComposeSerializer.importHTML(split.own),
                                                                               signature: nil))
        applyQuickQuote()
    }

    private func applyQuickQuote() {
        guard let selection = quickQuote, !quotedHTML.isEmpty else { return }
        quickQuote = nil
        let cut = QuickQuote.quote(selection, mode: mode, html: quotedHTML, text: quotedText)
        quotedHTML = cut.html
        quotedText = cut.text
        dirty = true
    }

    func startWithoutSignature() {
        guard !hasUserEdits, includesSignature else { return }
        loading = true
        includesSignature = false
        loading = false
    }

    static func prefixed(_ subject: String, mode: DraftMode) -> String {
        let prefix = mode == .forward ? "Fwd: " : "Re: "
        if mode == .new || subject.lowercased().hasPrefix(prefix.lowercased()) { return subject }
        return prefix + subject
    }

    func applyDefaultFrom(_ identity: FromIdentity) {
        guard !fromChosenByUser, fromReason == .accountDefault, identity != from else { return }
        from = identity
        if draftKey != nil { edited() }
    }

    func setResolvedFrom(_ identity: FromIdentity, reason: FromReason) {
        guard !fromChosenByUser else { return }
        from = identity
        fromReason = reason
    }

    func stopObserving() {
        observeTask?.cancel()
        snippetTask?.cancel()
        saveTask?.cancel()
    }

    func reloadEditor() { documentRevision += 1 }
}

extension ComposeSession: ActionHost {
    public func actionContext() -> ActionContext {
        ActionContext(scope: .composer, account: account.id, accountCount: services.accountCount(),
                      location: services.location(), selection: thread.map { [$0] } ?? [], focusedThread: thread,
                      focusedMessage: replyTo, hasRows: false, composer: id, canWrite: services.commands != nil,
                      canUndo: services.canUndo(), canRedo: services.canRedo())
    }
}

@MainActor
struct ComposeServices {
    let data: any MailDataSource
    let commands: (any MailCommanding)?
    let timing: ComposeTiming
    let recovery: any DraftRecoveryStoring
    let staging: any AttachmentStaging
    let calendar: Calendar
    let locale: Locale
    let accountCount: @MainActor () -> Int
    let location: @MainActor () -> MailLocation?
    let canUndo: @MainActor () -> Bool
    let canRedo: @MainActor () -> Bool
    let defaultFromSetting: @MainActor (AccountID) -> String?
    let rememberFrom: @MainActor (String, ThreadKey) -> Void
    let recordSnippetUse: @MainActor (String) -> Void
    let draftOpened: @MainActor (DraftKey) -> Void
    var openDrafts: OpenDraftRegistry = .shared
    // Where composers mark their own folder in use, so the sweep of unused draft folders leaves it alone
    var draftFolders: DraftFolderClaims = .shared

    var canPersist: Bool { commands != nil }

    var localOnlyReason: String { String(localized: "Drafts can't be saved here") }

    func draftRow(_ key: DraftKey) async -> DraftSummary? {
        do {
            for try await row in data.draft(key) { return row }
        } catch {}
        return nil
    }
}
