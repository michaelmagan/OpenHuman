import Foundation
import MailFeatures
import MailModel
import SwiftUI

/// Every modal destination of the phone shell. One value is presented at a time per slot (see `PhoneMail.sheet`
/// and `PhoneMail.nestedSheet`). A new destination is a case here, a `Kind`, its `style` and one line in
/// `PhoneSheetContent`; the view itself lives in the feature's own files.
enum PhoneSheet: Identifiable, Hashable {
    // Shell
    case mailboxes
    case search
    case settings(SettingsPage?)
    // Inbox and triage
    case splitPicker([ThreadKey])
    case importanceExplain(ThreadKey)
    case domainRuleConfirm(ThreadKey)
    // Pickers and overlays
    case labelPicker([ThreadKey])
    case movePicker([ThreadKey])
    case timePicker(PhoneTimePickRequest)
    case getMeToZero
    case reviewQueue
    case batchSend
    case actions(ThreadKey?)
    // Reader
    case contextSheet(ThreadKey)
    case attachment(PhoneAttachmentRef)
    case share(PhoneShareRequest)
    // Compose, presented over the composer through `nestedSheet`
    case fromPicker(ComposeSession.ID)
    case attachmentSource(ComposeSession.ID)
    case sendLater(ComposeSession.ID)
    case snippetPicker(ComposeSession.ID)
    // Search
    case savedSearches
    // Calendar
    case calendar
    case calendarConnect
    case calendarSources
    case eventDetail(PhoneEventRef)
    case eventEditor(PhoneEventEditorRoute)
    case availability(ComposeSession.ID)
    case slots(ThreadKey)
    case dayContext(Date)
    // Onboarding and feedback
    case welcomeTour
    case permissions
    case feedback

    enum Kind: String, CaseIterable, Sendable {
        case mailboxes, search, settings
        case splitPicker, importanceExplain, domainRuleConfirm
        case labelPicker, movePicker, timePicker, getMeToZero, reviewQueue, batchSend, actions
        case contextSheet, attachment, share
        case fromPicker, attachmentSource, sendLater, snippetPicker
        case savedSearches
        case calendar, calendarConnect, calendarSources, eventDetail, eventEditor, availability, slots, dayContext
        case welcomeTour, permissions, feedback
    }

    enum Style: Equatable {
        case sheet
        case fullScreen
    }

    var kind: Kind {
        switch self {
        case .mailboxes: .mailboxes
        case .search: .search
        case .settings: .settings
        case .splitPicker: .splitPicker
        case .importanceExplain: .importanceExplain
        case .domainRuleConfirm: .domainRuleConfirm
        case .labelPicker: .labelPicker
        case .movePicker: .movePicker
        case .timePicker: .timePicker
        case .getMeToZero: .getMeToZero
        case .reviewQueue: .reviewQueue
        case .batchSend: .batchSend
        case .actions: .actions
        case .contextSheet: .contextSheet
        case .attachment: .attachment
        case .share: .share
        case .fromPicker: .fromPicker
        case .attachmentSource: .attachmentSource
        case .sendLater: .sendLater
        case .snippetPicker: .snippetPicker
        case .savedSearches: .savedSearches
        case .calendar: .calendar
        case .calendarConnect: .calendarConnect
        case .calendarSources: .calendarSources
        case .eventDetail: .eventDetail
        case .eventEditor: .eventEditor
        case .availability: .availability
        case .slots: .slots
        case .dayContext: .dayContext
        case .welcomeTour: .welcomeTour
        case .permissions: .permissions
        case .feedback: .feedback
        }
    }

    /// Identity is the destination, not its payload: presenting `.settings(.general)` while Settings is up updates
    /// it in place instead of dismissing and presenting again.
    var id: String { kind.rawValue }

    var style: Style { kind.style }
    var detents: Set<PresentationDetent> {
        // Why: Remind me carries the condition toggle and the current reminder; at half height they fall below the fold
        if case .timePicker(let request) = self, request.purpose == .remind { return [.large] }
        return kind.detents
    }
}

extension PhoneSheet.Kind {
    var style: PhoneSheet.Style {
        switch self {
        case .calendar, .reviewQueue, .welcomeTour: .fullScreen
        default: .sheet
        }
    }

    var detents: Set<PresentationDetent> {
        switch self {
        case .mailboxes, .labelPicker, .movePicker, .timePicker, .actions, .fromPicker, .attachmentSource,
             .sendLater, .snippetPicker, .splitPicker, .importanceExplain, .domainRuleConfirm, .calendarSources,
             .availability, .slots, .dayContext, .savedSearches:
            [.medium, .large]
        default:
            [.large]
        }
    }
}
