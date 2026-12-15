import MailFeatures
import MailModel
import SwiftUI

/// What the day sheet lists for a day, apart from the view.
enum DayContextRows {
    struct Row: Equatable, Identifiable {
        enum Kind: Equatable { case event(copyKey: String, account: String?), free }
        let id: String
        let kind: Kind
        let time: String
        let title: String
    }

    /// All-day events first, then timed events in order, with the free stretches between them where the model has them.
    @MainActor
    static func rows(for day: CalendarSidebarModel.Day, sidebar: CalendarSidebarModel) -> [Row] {
        let events = day.events.sorted {
            if $0.isAllDay != $1.isAllDay { return $0.isAllDay }
            return $0.start < $1.start
        }
        var out = events.map { event in
            Row(id: "e|" + event.copyKey, kind: .event(copyKey: event.copyKey, account: event.account),
                time: sidebar.timeText(event.start, event.end, allDay: event.isAllDay),
                title: event.title.isEmpty ? String(localized: "(No title)") : event.title)
        }
        for slot in day.free {
            out.append(Row(id: "f|\(slot.start.timeIntervalSince1970)", kind: .free,
                           time: sidebar.timeText(slot.start, slot.end), title: String(localized: "Free")))
        }
        return out
    }

    /// A new event on `day` starts at the first working hour, or at the next half hour when the day is today.
    static func newEventStart(on day: Date, now: Date, zone: TimeZone, startHour: Int = 9) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let open = calendar.date(bySettingHour: startHour, minute: 0, second: 0, of: day) ?? day
        guard calendar.isDate(day, inSameDayAs: now), now > open else { return open }
        let half: TimeInterval = 30 * 60
        return Date(timeIntervalSinceReferenceDate: (now.timeIntervalSinceReferenceDate / half).rounded(.up) * half)
    }
}

/// The calendar for one day, opened from a date in an email: its events and free stretches, with a way to add one.
struct DayContextSheet: View {
    let phone: PhoneMail
    let day: Date
    @State private var openedSidebar = false
    @State private var loaded = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var sidebar: CalendarSidebarModel? { phone.environment.calendarSidebar }

    var body: some View {
        NavigationStack {
            Group {
                if let sidebar { content(sidebar) } else {
                    EditorMessage(title: String(localized: "No calendar here"),
                                  detail: String(localized: "Connect Google Calendar in Settings."),
                                  close: { dismiss() })
                }
            }
            .background(theme.window)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if let sidebar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { Task { await sidebar.moveDay(by: -1) } } label: {
                            Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Previous day").accessibilityIdentifier("day.previous")
                        Button { Task { await sidebar.moveDay(by: 1) } } label: {
                            Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Next day").accessibilityIdentifier("day.next")
                    }
                }
            }
        }
        .calendarToasts(phone)
        .task {
            guard let sidebar else { return }
            if !sidebar.isVisible {
                sidebar.setVisible(true)
                openedSidebar = true
            }
            await sidebar.show(day: day)
            loaded = true
        }
        .onDisappear { if openedSidebar { sidebar?.setVisible(false) } }
    }

    private var title: String {
        guard let sidebar, let shown = sidebar.days.first else {
            return day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
        return sidebar.dayHeader(shown)
    }

    @ViewBuilder
    private func content(_ sidebar: CalendarSidebarModel) -> some View {
        if let shown = sidebar.days.first {
            let rows = DayContextRows.rows(for: shown, sidebar: sidebar)
            List {
                if rows.isEmpty {
                    Text("Nothing on this day.").font(theme.snippet).foregroundStyle(theme.textSecondary)
                        .listRowBackground(theme.window)
                }
                ForEach(rows) { row in rowView(row, day: shown.start) }
                if let note = shown.note {
                    Text(verbatim: note).font(theme.caption).foregroundStyle(theme.textSecondary)
                        .listRowBackground(theme.window)
                }
                Button {
                    let start = DayContextRows.newEventStart(on: shown.start, now: sidebar.now(), zone: sidebar.timeZone)
                    phone.presentNested(.eventEditor(PhoneEventEditorRoute(start: start)))
                } label: {
                    Label("New event", systemImage: "plus").frame(minHeight: 44)
                }
                .listRowBackground(theme.window)
                .accessibilityIdentifier("day.newEvent")
            }
            .listStyle(.plain)
            .accessibilityIdentifier("day.list")
        } else if loaded, case .failed(let why) = sidebar.state {
            EditorMessage(title: String(localized: "Couldn't read your calendar"), detail: why, close: { dismiss() })
        } else {
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func rowView(_ row: DayContextRows.Row, day: Date) -> some View {
        switch row.kind {
        case .event(let copyKey, let account):
            Button {
                phone.presentNested(.eventDetail(PhoneEventRef(eventID: copyKey, calendarKey: account, day: day)))
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space3) {
                    Text(verbatim: row.time).font(theme.snippet).foregroundStyle(theme.textSecondary)
                        .frame(width: 110, alignment: .leading)
                    Text(verbatim: row.title).font(theme.body).foregroundStyle(theme.textPrimary)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(theme.window)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("day.event")
        case .free:
            HStack(spacing: theme.tokens.space3) {
                Text(verbatim: row.time).font(theme.snippet).foregroundStyle(theme.textSuccess)
                    .frame(width: 110, alignment: .leading)
                Text(verbatim: row.title).font(theme.snippet).foregroundStyle(theme.textSuccess)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .listRowBackground(theme.window)
            .accessibilityElement(children: .combine)
        }
    }
}
