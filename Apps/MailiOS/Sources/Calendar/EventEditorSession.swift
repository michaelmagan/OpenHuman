import Foundation
import MailFeatures
import MailModel
import Observation
import OpenHumanCore

/// Finds the event a route names among the events the calendar window holds.
enum PhoneEventLookup {
    @MainActor
    static func find(_ id: String, calendarKey: String? = nil, in window: CalendarWindowModel) -> CalendarEvent? {
        let shown = window.shownEvents
        if let exact = shown.first(where: { $0.copyKey == id }) { return exact }
        let key = calendarKey?.lowercased()
        let matches = shown.filter { $0.id == id || $0.copies.contains { $0.id == id } }
        if let key, let own = matches.first(where: { ($0.account ?? "").lowercased() == key }) { return own }
        return matches.first
    }
}

/// One open editor: an existing event through the window's card, or a new event through the sidebar's draft.
/// The window and sidebar models own every rule (field rights, repeating scopes, held writes, undo); this class
/// only gives the editor one shape over both, and holds nothing the models don't.
@MainActor @Observable
final class EventEditorSession {
    enum Origin: Equatable {
        case existing(eventID: String, calendarKey: String?, around: Date?)
        case newEvent(start: Date)
        case fromThread(ThreadKey)
        /// The sidebar already holds the draft (a scheduling reply began it).
        case adoptedDraft
    }

    enum Phase: Equatable {
        case starting
        case ready
        /// The event isn't on the calendar any more.
        case missing
        /// This calendar can't edit the event from Mail.
        case readOnly(String)
    }

    struct CalendarChoice: Identifiable, Hashable {
        let id: String
        let title: String
        var account: AccountID?
    }

    let window: CalendarWindowModel
    let origin: Origin
    private(set) var phase: Phase = .starting
    private(set) var isSaving = false
    private(set) var newCalendarChoices: [CalendarChoice] = []
    @ObservationIgnored private var kept: CalendarEventForm
    @ObservationIgnored private var initial: CalendarEventForm?
    @ObservationIgnored private var openedWindow = false
    @ObservationIgnored private(set) var started = false

    var sidebar: CalendarSidebarModel { window.sidebar }

    init(window: CalendarWindowModel, origin: Origin) {
        self.window = window
        self.origin = origin
        let now = window.now()
        kept = CalendarEventForm(start: now, end: now.addingTimeInterval(CalendarEventDraftBuilder.defaultDuration),
                                 timeZone: window.timeZone.identifier)
    }

    var isNew: Bool {
        if case .existing = origin { return false }
        return true
    }

    // MARK: Start and finish

    func start() async {
        guard !started else { return }
        started = true
        switch origin {
        case .existing(let id, let key, let around):
            if let card = window.card, card.event.copyKey == id || card.event.id == id {
                phase = ready(card)
                break
            }
            if !window.isOpen {
                await window.open(nil, around: around)
                openedWindow = true
            }
            guard let event = PhoneEventLookup.find(id, calendarKey: key, in: window) else {
                phase = .missing
                break
            }
            window.openEvent(event)
            phase = window.card.map(ready) ?? .missing
        case .newEvent(let start):
            await window.newEvent(start: start, end: start.addingTimeInterval(CalendarEventDraftBuilder.defaultDuration))
            phase = sidebar.draft == nil ? .missing : .ready
        case .fromThread(let thread):
            await sidebar.beginDraft(for: thread)
            phase = sidebar.draft == nil ? .missing : .ready
        case .adoptedDraft:
            phase = sidebar.draft == nil ? .missing : .ready
        }
        if isNew, phase == .ready {
            newCalendarChoices = await sidebar.draftCalendarChoices().map {
                CalendarChoice(id: $0.id, title: $0.title, account: $0.account)
            }
        }
        initial = phase == .ready ? form : nil
    }

    private func ready(_ card: CalendarEventCard) -> Phase {
        guard card.form != nil else {
            return .readOnly(card.reason ?? String(localized: "This calendar can't edit events from Mail. Change it in your calendar."))
        }
        return .ready
    }

    /// True once the model has taken the work: the card closed after a save, or the draft was made.
    var isDone: Bool {
        guard started, phase == .ready else { return false }
        return isNew ? sidebar.draft == nil : window.card == nil
    }

    /// Leaves the models as they were found; a save that was handed over is left to finish.
    func finish() {
        guard started else { return }
        if isNew {
            if sidebar.draft != nil { discardDraft() }
        } else {
            if window.card != nil, !isDone { window.closeCard() }
            if openedWindow { window.stepAside() }
        }
        openedWindow = false
    }

    private func discardDraft() {
        // Why: a draft begun on the calendar is dropped with the window's own bookkeeping; one begun from a
        // conversation is only cancelled, and closing the window here would take the calendar screen down
        if window.pendingIsFromCalendar {
            Task { await window.cancelPending() }
        } else {
            sidebar.cancelDraft()
        }
    }

    /// Cancel: the edits go, the event stays as it was.
    func cancel() {
        if isNew {
            discardDraft()
        } else {
            window.closeCard()
        }
    }

    /// Cancel when the editor sits over the event's detail: the detail keeps the card, with its edits undone.
    func revertEdits() {
        guard !isNew, let event = window.card?.event else { return }
        window.openEvent(event)
    }

    var hasChanges: Bool {
        if isNew { return initial.map { $0 != form } ?? false }
        return window.card?.hasChanges ?? false
    }

    // MARK: The form

    var form: CalendarEventForm {
        get {
            let current: CalendarEventForm?
            if isNew {
                current = sidebar.draft.map { CalendarEventForm(draft: $0) }
            } else {
                current = window.card?.form
            }
            return current ?? kept
        }
        set {
            kept = newValue
            if isNew {
                guard let current = sidebar.draft else { return }
                sidebar.draft = newValue.applying(to: current)
            } else {
                guard window.card?.form != nil else { return }
                window.card?.form = newValue
            }
        }
    }

    var rights: CalendarFieldRights { isNew ? sidebar.draftRights : (window.card?.rights ?? .all) }
    var meetLink: URL? { isNew ? nil : window.card?.event.meetLink }
    var zone: TimeZone { isNew ? sidebar.timeZone : window.cardTimeZone }
    var provenance: String? { sidebar.draft.flatMap { $0.provenance.isEmpty ? nil : $0.provenance } }
    var secondTime: String? {
        guard isNew, let draft = sidebar.draft else { return nil }
        return sidebar.secondTimeText(draft.start, draft.end, allDay: draft.isAllDay)
    }

    // MARK: Guests and updates

    var pendingGuest: String {
        get { isNew ? sidebar.pendingGuest : (window.card?.pendingGuest ?? "") }
        set {
            if isNew { sidebar.pendingGuest = newValue } else { window.card?.pendingGuest = newValue }
        }
    }

    var pendingGuestNote: String? { isNew ? sidebar.pendingGuestNote : window.card?.pendingGuestNote }

    func suggestGuests(_ prefix: String) async -> [EmailAddress] {
        await sidebar.guestSuggestions(prefix)
    }

    var asksSendUpdates: Bool {
        if isNew { return sidebar.draft.map { sidebar.asksSendUpdates(for: $0) } ?? false }
        return window.card.map { window.asksSendUpdates(for: $0) } ?? false
    }

    var sendUpdates: CalendarSendUpdates {
        get {
            if isNew { return sidebar.draft?.sendUpdates ?? .none }
            return window.card.map { window.sendUpdates(for: $0) } ?? .none
        }
        set {
            if isNew { sidebar.draft?.sendUpdates = newValue } else { window.chooseSendUpdates(newValue) }
        }
    }

    // MARK: Calendar

    var calendarChoices: [CalendarChoice] {
        if isNew { return newCalendarChoices }
        return window.sources.map { CalendarChoice(id: $0.key, title: $0.title) }
    }

    var selectedCalendar: String {
        if isNew { return (sidebar.draftCalendarAccount ?? "").lowercased() }
        return form.calendarKey
    }

    var calendarName: String {
        if isNew { return sidebar.calendarLine }
        let key = window.card?.calendarKey ?? ""
        return key.isEmpty ? sidebar.providerName : key
    }

    func chooseCalendar(_ id: String) {
        if isNew {
            guard let account = newCalendarChoices.first(where: { $0.id == id })?.account else { return }
            Task { await sidebar.chooseDraftCalendar(account: account) }
        } else {
            form.calendarKey = id
        }
    }

    // MARK: Status and save

    /// Why the event can't be saved yet, or what the calendar said about the last try.
    var note: String? {
        if isNew {
            if sidebar.createRefusal == nil, let problem = sidebar.draft?.problem { return problem }
            return sidebar.draftNote.flatMap { $0 == sidebar.createRefusal ? nil : $0 }
        }
        guard let card = window.card, let note = card.note, note != card.reason, note != card.rights.summary else { return nil }
        return note
    }

    /// The calendar's refusal to create here, shown at the top of a new event.
    var refusal: String? { isNew ? sidebar.createRefusal : window.card?.rights.summary }

    var canSave: Bool {
        guard phase == .ready, !isSaving else { return false }
        if isNew { return sidebar.canCreate }
        guard let card = window.card else { return false }
        return card.hasChanges && card.form?.problem == nil
    }

    func save() async {
        guard phase == .ready, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        if isNew { _ = await sidebar.createEvent() } else { await window.saveCard() }
    }

    // MARK: Repeating events

    var scopeQuestion: CalendarScopeQuestion? {
        guard !isNew, let question = window.scopeQuestion, question.action == .save else { return nil }
        return question
    }

    func answer(_ scope: CalendarRecurrenceScope) async {
        await window.answerRecurrenceScope(scope)
    }

    func dismissScopeQuestion() async {
        guard window.scopeQuestion != nil, window.removeQuestion == nil else { return }
        await window.escape()
    }
}
