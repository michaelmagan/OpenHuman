import MailFeatures
import MailModel
import SwiftUI

/// A month grid with one dot per source colour on days that have events. The picked day's events list below it.
struct CalendarMonthGridView: View {
    let presentation: PhoneCalendarPresentation
    @Binding var selectedDay: Date
    let select: (CalendarEvent) -> Void
    @Environment(\.touch) private var theme
    @Environment(\.verticalSizeClass) private var verticalSize

    var body: some View {
        Group {
            if verticalSize == .compact {
                ScrollView { grid }
            } else {
                VStack(spacing: 0) {
                    grid
                    Divider().overlay(theme.hairline).padding(.top, theme.tokens.space2)
                    CalendarAgendaView(presentation: presentation, onlyDay: selectedDay, select: select)
                }
            }
        }
        .accessibilityIdentifier("calendar.month")
    }

    private var grid: some View {
        let weeks = presentation.monthWeeks()
        return VStack(spacing: 0) {
            weekdayHeader
            VStack(spacing: 0) {
                ForEach(Array(weeks.enumerated()), id: \.offset) { _, week in
                    HStack(spacing: 0) {
                        ForEach(week) { day in cell(day) }
                    }
                }
            }
            .padding(.horizontal, theme.tokens.space2)
        }
    }

    private var weekdayHeader: some View {
        HStack(spacing: 0) {
            ForEach(Array(presentation.weekdaySymbols.enumerated()), id: \.offset) { _, symbol in
                Text(symbol)
                    .font(theme.caption)
                    .foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, theme.tokens.space2)
        .padding(.vertical, theme.tokens.space1)
        .accessibilityHidden(true)
    }

    private func cell(_ day: PhoneCalendarPresentation.MonthDay) -> some View {
        let picked = presentation.calendar.isDate(day.day, inSameDayAs: selectedDay)
        let today = day.cell.isToday
        return Button { selectedDay = day.day } label: {
            VStack(spacing: 3) {
                Text(presentation.dayNumber(day.day))
                    .font(theme.body)
                    .foregroundStyle(today ? theme.onAccent : (day.cell.isInMonth ? theme.textPrimary : theme.textTertiary))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(today ? theme.accent : .clear))
                    .overlay(Circle().strokeBorder(picked && !today ? theme.accent : .clear, lineWidth: 1.5))
                HStack(spacing: 3) {
                    ForEach(day.dots, id: \.self) { index in
                        Circle().fill(CalendarPalette.dot(index, theme: theme)).frame(width: 6, height: 6)
                    }
                }
                .frame(height: 6)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label(day))
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private func label(_ day: PhoneCalendarPresentation.MonthDay) -> String {
        let count = day.cell.events.count + day.cell.more
        let date = presentation.sectionTitle(day.day)
        if count == 0 { return date }
        return String(localized: "\(date), \(count) events")
    }
}
