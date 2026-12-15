import MailFeatures
import MailModel
import SwiftUI

/// The hour grid for one, three or seven days: an all-day strip, overlap columns, a now line, tap an empty slot to
/// start an event.
struct CalendarDayGridView: View {
    let presentation: PhoneCalendarPresentation
    let select: (CalendarEvent) -> Void
    let createAt: (Date) -> Void
    @ScaledMetric(relativeTo: .body) private var hourHeight: CGFloat = 56
    @ScaledMetric(relativeTo: .body) private var gutterWidth: CGFloat = 46
    @Environment(\.touch) private var theme

    private static let allDayLane: CGFloat = 24

    var body: some View {
        let grid = presentation.timeGrid()
        VStack(spacing: 0) {
            dayHeaders(grid)
            if grid.allDayLanes > 0 { allDayStrip(grid) }
            Divider().overlay(theme.hairline)
            ScrollViewReader { proxy in
                ScrollView {
                    GeometryReader { geometry in
                        let columnWidth = max((geometry.size.width - gutterWidth) / CGFloat(max(grid.days.count, 1)), 1)
                        ZStack(alignment: .topLeading) {
                            hourLines(width: geometry.size.width)
                            slotTargets(grid, columnWidth: columnWidth)
                            ForEach(grid.blocks) { block in
                                blockView(block, columnWidth: columnWidth)
                            }
                            if let mark = grid.now { nowLine(mark, columnWidth: columnWidth) }
                        }
                    }
                    .frame(height: hourHeight * 24)
                }
                .onAppear { proxy.scrollTo(grid.openingHour, anchor: .top) }
                .onChange(of: presentation.period) { proxy.scrollTo(grid.openingHour, anchor: .top) }
            }
        }
        .accessibilityIdentifier("calendar.grid")
    }

    // MARK: Header

    private func dayHeaders(_ grid: CalendarTimeGrid) -> some View {
        HStack(spacing: 0) {
            Text(grid.zoneLabel)
                .font(theme.caption)
                .foregroundStyle(theme.textTertiary)
                .frame(width: gutterWidth)
            ForEach(Array(grid.days.enumerated()), id: \.offset) { _, day in
                let today = presentation.isToday(day)
                VStack(spacing: 2) {
                    Text(presentation.weekdayLabel(day))
                        .font(theme.caption)
                        .foregroundStyle(today ? theme.accent : theme.textSecondary)
                    Text(presentation.dayNumber(day))
                        .font(theme.bodyStrong)
                        .foregroundStyle(today ? theme.onAccent : theme.textPrimary)
                        .frame(minWidth: 30, minHeight: 30)
                        .background(Circle().fill(today ? theme.accent : .clear))
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
        }
        .padding(.vertical, theme.tokens.space2)
    }

    private func allDayStrip(_ grid: CalendarTimeGrid) -> some View {
        GeometryReader { geometry in
            let columnWidth = max((geometry.size.width - gutterWidth) / CGFloat(max(grid.days.count, 1)), 1)
            ZStack(alignment: .topLeading) {
                ForEach(grid.allDay) { bar in
                    let style = CalendarEventStyle(colorIndex: bar.colorIndex, isDeclined: bar.event.drawnAttendance == .declined,
                                                   isInvited: bar.event.drawnAttendance == .invited,
                                                   isTentative: bar.event.drawnAttendance == .maybe, isPast: false,
                                                   tokens: theme.tokens)
                    Button { select(bar.event) } label: {
                        Text(bar.event.title.isEmpty ? String(localized: "(No title)") : bar.event.title)
                            .font(theme.caption)
                            .foregroundStyle(style.text)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .frame(width: columnWidth * CGFloat(bar.lastDay - bar.firstDay + 1) - 2,
                                   height: Self.allDayLane - 2, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 4).fill(style.fill))
                    }
                    .buttonStyle(.plain)
                    .offset(x: gutterWidth + columnWidth * CGFloat(bar.firstDay), y: CGFloat(bar.lane) * Self.allDayLane)
                    .accessibilityLabel("\(bar.event.title), all day")
                }
            }
        }
        .frame(height: CGFloat(grid.allDayLanes) * Self.allDayLane + 4)
    }

    // MARK: Body

    private func hourLines(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<24, id: \.self) { hour in
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
                        .padding(.leading, gutterWidth)
                    Text(hour == 0 ? "" : presentation.hourLabel(hour))
                        .font(theme.caption)
                        .foregroundStyle(theme.textTertiary)
                        .frame(width: gutterWidth - 6, alignment: .trailing)
                        .offset(y: -7)
                }
                .frame(height: hourHeight, alignment: .topLeading)
                .id(hour)
            }
        }
        .frame(width: width, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func slotTargets(_ grid: CalendarTimeGrid, columnWidth: CGFloat) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .frame(width: columnWidth * CGFloat(grid.days.count), height: hourHeight * 24)
            .offset(x: gutterWidth)
            .gesture(SpatialTapGesture().onEnded { tap in
                let index = min(max(Int(tap.location.x / columnWidth), 0), grid.days.count - 1)
                let fraction = Double(tap.location.y / (hourHeight * 24))
                createAt(CalendarDragMath.time(atFraction: fraction, on: grid.days[index], calendar: presentation.calendar))
            })
            .accessibilityHidden(true)
    }

    private func blockView(_ block: CalendarTimeGrid.Block, columnWidth: CGFloat) -> some View {
        let style = CalendarEventStyle(block, tokens: theme.tokens)
        let width = columnWidth / CGFloat(max(block.columns, 1))
        let height = max(CGFloat(block.height) * hourHeight * 24, 18)
        let row = presentation.rows(on: presentation.period.days[block.dayIndex]).first { $0.event.copyKey == block.event.copyKey }
        return Button { select(block.event) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(block.event.title.isEmpty ? String(localized: "(No title)") : block.event.title)
                    .font(theme.caption.weight(.semibold))
                    .strikethrough(block.isDeclined)
                if height > 38, let row {
                    Text(row.timeText).font(theme.caption)
                }
            }
            .foregroundStyle(style.text)
            .lineLimit(2)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .frame(width: width - 2, height: height - 1, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 5).fill(style.fill))
            .overlay(alignment: .leading) { Rectangle().fill(style.bar).frame(width: 3) }
            .overlay {
                if let border = style.border {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(border, style: StrokeStyle(lineWidth: 1, dash: style.dash))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .offset(x: gutterWidth + columnWidth * CGFloat(block.dayIndex) + width * CGFloat(block.column),
                y: CGFloat(block.top) * hourHeight * 24)
        .accessibilityLabel(row?.accessibilityLabel ?? block.event.title)
    }

    private func nowLine(_ mark: CalendarTimeGrid.NowMark, columnWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Circle().fill(theme.textDanger).frame(width: 8, height: 8)
            Rectangle().fill(theme.textDanger).frame(height: 1)
        }
        .frame(width: columnWidth + 4, alignment: .leading)
        .offset(x: gutterWidth + columnWidth * CGFloat(mark.dayIndex) - 4,
                y: CGFloat(mark.offset) * hourHeight * 24 - 4)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
