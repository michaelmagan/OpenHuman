import MailFeatures
import SwiftUI

enum PhoneSheetSlot {
    /// Presented from the shell over the mailbox.
    case root
    /// Presented over a root sheet, a full-screen destination or the composer (pickers, event detail).
    case nested
}

extension View {
    /// The single place that turns `PhoneMail.sheet` / `PhoneMail.nestedSheet` into presentations.
    func phoneSheetHost(_ phone: PhoneMail, slot: PhoneSheetSlot = .root) -> some View {
        modifier(PhoneSheetHost(phone: phone, slot: slot))
    }
}

struct PhoneSheetHost: ViewModifier {
    let phone: PhoneMail
    let slot: PhoneSheetSlot
    @Environment(\.touch) private var theme

    func body(content: Content) -> some View {
        content
            .sheet(item: binding(for: .sheet), onDismiss: { phone.sheetDidDismiss() }) { sheet in
                presented(sheet)
            }
            .fullScreenCover(item: binding(for: .fullScreen), onDismiss: { phone.sheetDidDismiss() }) { sheet in
                presented(sheet)
            }
            .phoneOverlayBridge(phone, enabled: slot == .root)
    }

    @ViewBuilder
    private func presented(_ sheet: PhoneSheet) -> some View {
        let view = PhoneSheetContent(phone: phone, sheet: sheet)
            .presentationDetents(sheet.detents)
            .presentationBackground(sheet.kind == .mailboxes ? theme.sidebar : theme.window)
        // Why: a nested destination must not host itself; one level covers pickers over sheets and the composer
        if slot == .root { view.phoneSheetHost(phone, slot: .nested) } else { view }
    }

    private func binding(for style: PhoneSheet.Style) -> Binding<PhoneSheet?> {
        Binding(get: {
            let current = slot == .root ? phone.sheet : phone.nestedSheet
            return current?.style == style ? current : nil
        }, set: { value in
            guard value == nil else { return }
            switch slot {
            case .root: if phone.sheet?.style == style { phone.sheet = nil }
            case .nested: if phone.nestedSheet?.style == style { phone.nestedSheet = nil }
            }
        })
    }
}

/// Maps a destination to its view. Adding a destination is one `case` here.
struct PhoneSheetContent: View {
    let phone: PhoneMail
    let sheet: PhoneSheet

    var body: some View {
        switch sheet {
        case .mailboxes: MailboxesSheet(phone: phone)
        case .search: SearchSheet(phone: phone)
        case .settings(let page): SettingsSheet(phone: phone, initialPage: page)
        case .remind(let target): RemindSheet(phone: phone, target: target)
        case .splitPicker(let keys): SplitPickerSheet(phone: phone, threads: keys)
        case .importanceExplain(let key): ImportanceExplainSheet(phone: phone, thread: key)
        case .domainRuleConfirm(let key): DomainRuleConfirmSheet(phone: phone, thread: key)
        case .labelPicker(let keys): LabelPickerSheet(phone: phone, threads: keys)
        case .movePicker(let keys): MovePickerSheet(phone: phone, threads: keys)
        case .timePicker(let request): TimePickerSheet(phone: phone, request: request)
        case .getMeToZero: GetMeToZeroSheet(phone: phone)
        case .reviewQueue: ReviewQueueScreen(phone: phone)
        case .batchSend: BatchSendSheet(phone: phone)
        case .actions(let key): ActionsSheet(phone: phone, thread: key)
        case .contextSheet(let key): ContextSheet(phone: phone, thread: key)
        case .attachment(let ref): AttachmentPreviewSheet(phone: phone, attachment: ref)
        case .share(let request): ShareSheet(phone: phone, request: request)
        case .fromPicker(let id): FromPickerSheet(phone: phone, session: id)
        case .attachmentSource(let id): AttachmentSourceSheet(phone: phone, session: id)
        case .sendLater(let id): SendLaterSheet(phone: phone, session: id)
        case .snippetPicker(let id): SnippetPickerSheet(phone: phone, session: id)
        case .savedSearches: SavedSearchesSheet(phone: phone)
        case .calendar: CalendarScreen(phone: phone)
        case .calendarConnect: CalendarConnectCard(phone: phone)
        case .calendarSources: CalendarSourcesSheet(phone: phone)
        case .eventDetail(let ref): EventDetailSheet(phone: phone, event: ref)
        case .eventEditor(let route): EventEditorSheet(phone: phone, route: route)
        case .availability(let id): AvailabilitySheet(phone: phone, session: id)
        case .slots(let key): SlotCardSheet(phone: phone, thread: key)
        case .dayContext(let day): DayContextSheet(phone: phone, day: day)
        case .welcomeTour: WelcomeTourScreen(phone: phone)
        case .permissions: PermissionsSheet(phone: phone)
        case .feedback: FeedbackSheet(phone: phone)
        }
    }
}
