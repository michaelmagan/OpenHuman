import MailFeatures
import MailModel
import SwiftUI

/// The default view: events grouped by day, all-day first, with a marker at the current time.
struct CalendarAgendaView: View {
    let presentation: PhoneCalendarPresentation
    /// Limits the list to one day (the month view shows the picked day below its grid)
    var onlyDay: Date?
    let select: (CalendarEvent) -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    let sections = shownSections
                    ForEach(sections) { section in
                        Section {
                            if section.rows.isEmpty {
                                Text("No events")
                                    .font(theme.snippet)
                                    .foregroundStyle(theme.textTertiary)
                                    .padding(.horizontal, theme.gutter)
                                    .padding(.vertical, theme.tokens.space3)
                            }
                            ForEach(Array(section.rows.enumerated()), id: \.element.id) { index, row in
                                if presentation.nowMarkerIndex(in: section) == index { NowMarker() }
                                AgendaRow(row: row) { select(row.event) }
                            }
                            if presentation.nowMarkerIndex(in: section) == section.rows.count, !section.rows.isEmpty {
                                NowMarker()
                            }
                        } header: {
                            header(section)
                        }
                        .id(section.id)
                    }
                    if sections.isEmpty {
                        Text("Nothing planned")
                            .font(theme.snippet)
                            .foregroundStyle(theme.textTertiary)
                            .frame(maxWidth: .infinity)
                            .padding(theme.tokens.space8)
                    }
                }
            }
            .onAppear { scrollToToday(proxy) }
            .onChange(of: presentation.period) { scrollToToday(proxy) }
        }
        .accessibilityIdentifier("calendar.agenda")
    }

    private var shownSections: [PhoneCalendarPresentation.Section] {
        let all = presentation.sections()
        guard let onlyDay else { return all }
        let calendar = presentation.calendar
        let matching = all.filter { calendar.isDate($0.day, inSameDayAs: onlyDay) }
        if !matching.isEmpty { return matching }
        return [PhoneCalendarPresentation.Section(day: calendar.startOfDay(for: onlyDay),
                                                  isToday: presentation.isToday(onlyDay), rows: [])]
    }

    private func scrollToToday(_ proxy: ScrollViewProxy) {
        guard onlyDay == nil, let today = presentation.sections().first(where: \.isToday) else { return }
        proxy.scrollTo(today.id, anchor: .top)
    }

    private func header(_ section: PhoneCalendarPresentation.Section) -> some View {
        HStack {
            Text(presentation.sectionTitle(section.day))
                .font(theme.bodyStrong)
                .foregroundStyle(section.isToday ? theme.accent : theme.textPrimary)
            if section.isToday {
                Text("Today").font(theme.chip).foregroundStyle(theme.accent)
            }
            Spacer()
        }
        .padding(.horizontal, theme.gutter)
        .padding(.vertical, theme.tokens.space2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.window)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct NowMarker: View {
    @Environment(\.touch) private var theme

    var body: some View {
        HStack(spacing: 0) {
            Circle().fill(theme.accent).frame(width: 8, height: 8)
            Rectangle().fill(theme.accent).frame(height: 1)
        }
        .padding(.horizontal, theme.gutter)
        .padding(.vertical, theme.tokens.space1)
        .accessibilityLabel("Now")
    }
}

private struct AgendaRow: View {
    let row: PhoneCalendarPresentation.Row
    let action: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        let style = CalendarEventStyle(row, tokens: theme.tokens)
        Button(action: action) {
            HStack(alignment: .top, spacing: theme.tokens.space3) {
                RoundedRectangle(cornerRadius: 2).fill(style.bar).frame(width: 4)
                VStack(alignment: .leading, spacing: theme.tokens.space1) {
                    Text(row.displayTitle)
                        .font(row.isNow ? theme.bodyStrong : theme.body)
                        .foregroundStyle(row.isDeclined ? theme.textTertiary : theme.textPrimary)
                        .strikethrough(row.isDeclined)
                    Text(row.timeText)
                        .font(theme.snippet)
                        .foregroundStyle(row.isNow ? theme.accent : theme.textSecondary)
                    if let location = row.location {
                        Label(location, systemImage: "mappin.and.ellipse")
                            .font(theme.snippet)
                            .foregroundStyle(theme.textTertiary)
                            .labelStyle(.titleAndIcon)
                    }
                }
                Spacer(minLength: 0)
                if row.isInvited {
                    Image(systemName: "questionmark.circle").foregroundStyle(theme.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, theme.gutter)
            .padding(.vertical, theme.tokens.space2)
            .frame(minHeight: 52, alignment: .leading)
            .opacity(row.isPast || row.isDeclined ? 0.6 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityHint("Opens the event")
    }
}
