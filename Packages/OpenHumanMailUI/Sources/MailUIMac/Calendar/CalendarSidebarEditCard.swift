import AppKit
import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

// An event the user organizes, changed in place: it floats over the day as a new event does, with the calendar's own
// fields and save. Open in Calendar carries what was typed to the calendar for the fields that need more room.
struct CalendarSidebarEditOverlay: View {
    @Bindable var window: CalendarWindowModel
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            if let card = window.sidebarCard {
                theme.component.sidebar.bg.color.opacity(0.55)
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .transition(.opacity)
                    .accessibilityHidden(true)
                GeometryReader { proxy in
                    let inset = theme.space3
                    let width = max(proxy.size.width - 2 * inset, 0)
                    CalendarSidebarEditCard(window: window, card: card, width: width,
                                            maxHeight: max(proxy.size.height - 2 * inset, 160))
                        .frame(width: width)
                        .clipShape(RoundedRectangle(cornerRadius: theme.radiusLG, style: .continuous))
                        .themeShadow(theme.component.popover.shadow)
                        .padding(inset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .transition(reduceMotion ? AnyTransition.opacity
                                         : AnyTransition.offset(y: AppZoom.scaled(-8)).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.24), value: window.sidebarCard != nil)
    }
}

struct CalendarSidebarEditCard: View {
    @Bindable var window: CalendarWindowModel
    let card: CalendarEventCard
    var width: CGFloat
    var maxHeight: CGFloat
    @Environment(\.theme) private var theme

    var body: some View {
        CalendarCardColumn(maxHeight: maxHeight) {
            header
            CalendarCardScroll(width: width) {
                fields.padding(theme.space4)
            }
            .calendarCardScrolls()
            Rectangle().fill(theme.borderHairline.color).frame(height: theme.borderWidthHairline)
            Group {
                if let question = window.sidebarScopeQuestion { scopeQuestion(question) } else { actions }
            }
            .padding(.horizontal, theme.space4)
            .padding(.vertical, theme.space3)
        }
        .environment(\.timeZone, window.cardTimeZone)
        .onExitCommand { window.escapeSidebarEdit() }
        .background {
            RoundedRectangle(cornerRadius: theme.radiusLG, style: .continuous)
                .fill(theme.component.popover.bg.color)
                .overlay(RoundedRectangle(cornerRadius: theme.radiusLG, style: .continuous)
                    .strokeBorder(theme.borderHairline.color, lineWidth: theme.borderWidthHairline))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Edit \(card.event.title)")
        .accessibilityIdentifier("calendar.edit")
    }

    private var header: some View {
        HStack(spacing: theme.space3) {
            Circle().fill(CalendarDayView.calendarColor(window.colorIndex(for: card.event), theme: theme))
                .frame(width: AppZoom.scaled(10), height: AppZoom.scaled(10))
                .accessibilityHidden(true)
            Text("Edit event")
                .themeFont(theme.typeLabel).foregroundStyle(theme.textSecondary.color)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: theme.space2)
            Button { window.cancelSidebarEdit() } label: {
                Image(systemName: "xmark").font(.zoomedSystem(size: 11, weight: .semibold))
                    .frame(width: AppZoom.scaled(22), height: AppZoom.scaled(22))
                    .background(Circle().fill(theme.textPrimary.color.opacity(CalendarFormMetrics.sectionFillOpacity * 2)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.textSecondary.color)
            .help("Close  Esc")
            .accessibilityLabel("Close")
            .accessibilityIdentifier("calendar.edit.close")
        }
        .padding(.leading, theme.space5)
        .padding(.trailing, theme.space3)
        .frame(height: CalendarDraftEditor.headerHeight)
    }

    private var fields: some View {
        let form = card.form ?? CalendarEventForm(event: card.event, calendarKey: card.calendarKey,
                                                  defaultZone: window.cardTimeZone.identifier)
        return VStack(alignment: .leading, spacing: theme.space3) {
            if !card.copies.isEmpty { CalendarEventCardCopiesView(card: card, model: window) }
            CalendarEventFormView(
                form: Binding(get: { window.card?.form ?? form }, set: { window.card?.form = $0 }),
                rights: card.rights, timeZone: window.cardTimeZone, idPrefix: "calendar.edit",
                meetLink: card.event.meetLink,
                calendarChoices: window.sources.map { (key: $0.key, title: $0.title) },
                asksSendUpdates: window.asksSendUpdates(for: card),
                sendUpdates: Binding(get: { window.sendUpdates(for: window.card ?? card) },
                                     set: { window.chooseSendUpdates($0) }),
                calendarName: card.calendarKey.isEmpty ? window.sidebar.providerName : card.calendarKey,
                suggestGuests: { [sidebar = window.sidebar] prefix in await sidebar.guestSuggestions(prefix) },
                pendingGuest: Binding(get: { window.card?.pendingGuest ?? "" }, set: { window.card?.pendingGuest = $0 }),
                pendingGuestNote: card.pendingGuestNote)
                .id(card.event.id)
            if let note = card.note, note != card.reason, note != card.rights.summary {
                Text(note).themeFont(theme.typeMeta).foregroundStyle(theme.textDanger.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("calendar.edit.note")
            }
        }
    }

    private var actions: some View {
        HStack(spacing: theme.space3) {
            Button("Open in Calendar") { Task { await window.openSidebarEditInCalendar() } }
                .buttonStyle(.link)
                .themeFont(theme.typeMeta)
                .lineLimit(1)
                .help("Continue in Calendar, with guests, alerts and more")
                .accessibilityIdentifier("calendar.edit.openInCalendar")
            Spacer(minLength: 0)
            Button("Cancel") { window.cancelSidebarEdit() }
                .help("Cancel the changes  Esc")
                .accessibilityIdentifier("calendar.edit.cancel")
            // Why: Return types a new line in the notes and adds a guest, so Save takes Command-Return
            Button("Save") { Task { await window.saveCard() } }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentFill.color)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!card.hasChanges)
                .help("Save the changes  ⌘↵")
                .accessibilityHint(String(localized: "Command-Return"))
                .accessibilityIdentifier("calendar.edit.save")
        }
    }

    private func scopeQuestion(_ question: CalendarScopeQuestion) -> some View {
        VStack(alignment: .leading, spacing: theme.space3) {
            Text(question.text).themeFont(theme.typeMeta).foregroundStyle(theme.textPrimary.color)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(question.scopes, id: \.self) { scope in
                Button { Task { await window.answerRecurrenceScope(scope) } } label: {
                    Text(scope.title).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("calendar.edit.scope.\(scope.rawValue)")
            }
            HStack {
                Spacer(minLength: 0)
                Button("Cancel") { window.dismissSidebarScopeQuestion() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("calendar.edit.scope.cancel")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.edit.scopeQuestion")
    }
}
