import Foundation
import MailModel

// An event the user organizes is changed in the sidebar with the same card, rights and save as in the calendar: the
// sidebar shows `card` while it is the one opened there, and Save, the repeating-event question and Cancel act on it.
extension CalendarWindowModel {
    /// The card the sidebar edits, or nil when there is none or the calendar shows it.
    public var sidebarCard: CalendarEventCard? {
        guard !isOpen, let card, card.identity == sidebarCardID else { return nil }
        return card
    }

    /// The question asked before saving the sidebar's card of a repeating event.
    public var sidebarScopeQuestion: CalendarScopeQuestion? {
        guard let question = scopeQuestion, question.action == .save, let card = sidebarCard,
              question.eventID == card.event.copyKey else { return nil }
        return question
    }

    /// Opens the event's card in the sidebar, prefilled with its values. Returns false and leaves nothing open when the
    /// event's calendar cannot change its title or time from Mail; the calendar's own editor is then the place for it.
    @discardableResult
    public func editInSidebar(_ event: CalendarEvent, calendarKey: String) async -> Bool {
        guard !isOpen, !event.id.isEmpty, !event.id.hasPrefix(CalendarSidebarModel.placeholderPrefix) else { return false }
        adopt(await calendarSources())
        var target = event
        let key = calendarKey.lowercased()
        if target.account == nil, !key.isEmpty { target.account = key }
        let selected = selectedEventID
        openEvent(target)
        guard let opened = card, Self.editsInSidebar(opened) else {
            closeCard()
            selectedEventID = selected
            return false
        }
        sidebarCardID = opened.identity
        return true
    }

    /// Whether the card can be edited in the sidebar: a full form whose content the user may change.
    public static func editsInSidebar(_ card: CalendarEventCard) -> Bool {
        guard card.form != nil, card.pendingMove == nil else { return false }
        return CalendarCardMode.contentFields.contains { card.rights.access($0) == .editable }
    }

    public func cancelSidebarEdit() {
        guard sidebarCard != nil else { return }
        closeCard()
    }

    public func dismissSidebarScopeQuestion() {
        guard sidebarScopeQuestion != nil else { return }
        scopeQuestion = nil
    }

    /// Esc in the sidebar's card: the repeating-event question first, then the card.
    public func escapeSidebarEdit() {
        if sidebarScopeQuestion != nil { dismissSidebarScopeQuestion() } else { cancelSidebarEdit() }
    }

    /// Carries the sidebar's card, with what was typed, to the calendar for the fields the sidebar has no room for.
    public func openSidebarEditInCalendar() async {
        guard let current = sidebarCard else { return }
        scopeQuestion = nil
        await open(around: current.form?.start ?? current.start)
    }
}
