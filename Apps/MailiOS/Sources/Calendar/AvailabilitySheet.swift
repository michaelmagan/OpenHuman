import MailFeatures
import MailModel
import SwiftUI
import UIKit

/// The rows of the day's time grid and which of them the offered times cover. Pure, so it is checkable without a view.
enum AvailabilityGrid {
    struct Row: Equatable, Identifiable {
        let start: Date
        let isOffered: Bool
        var id: Date { start }
    }

    /// One row per step across the working hours of `day`.
    static func rows(day: Date, options: CalendarAvailability.Options, offered: [CalendarAvailability.Slot],
                     zone: TimeZone) -> [Row] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let midnight = calendar.startOfDay(for: day)
        guard let open = calendar.date(byAdding: .hour, value: options.startHour, to: midnight),
              let close = calendar.date(byAdding: .hour, value: options.endHour, to: midnight), close > open else { return [] }
        let step = max(min(options.step, 30 * 60), 15 * 60)
        var out: [Row] = []
        var cursor = open
        while cursor < close {
            out.append(Row(start: cursor, isOffered: offered.contains { $0.contains(cursor) }))
            cursor = cursor.addingTimeInterval(step)
        }
        return out
    }

    /// The row a vertical position falls on, given each row's frame top to bottom; a gap or a position past either end
    /// counts for the nearest row, so a finger that slips off the grid keeps the stretch it has.
    static func rowIndex(at y: CGFloat, frames: [CGRect]) -> Int? {
        guard !frames.isEmpty else { return nil }
        if let hit = frames.firstIndex(where: { y >= $0.minY && y < $0.maxY }) { return hit }
        if y < frames[0].minY { return 0 }
        if y >= frames[frames.count - 1].maxY { return frames.count - 1 }
        return frames.indices.min { abs(frames[$0].midY - y) < abs(frames[$1].midY - y) }
    }

    /// The times a press-and-drag from one row to another hands to `CalendarSidebarModel.dragOffered`: the stretch
    /// covers both rows and everything between, whichever way the finger moved. The start sits inside the pressed
    /// row, so the model removes the stretch when that row was offered and offers it otherwise.
    static func dragSpan(anchor: Int, current: Int, rows: [Row], step: TimeInterval) -> (from: Date, to: Date)? {
        guard rows.indices.contains(anchor), rows.indices.contains(current) else { return nil }
        let low = rows[min(anchor, current)].start
        let high = rows[max(anchor, current)].start.addingTimeInterval(step)
        if current >= anchor { return (low, high) }
        // Dragging up: the pressed row is the last one, so the start is inside it, not at the top
        return (high.addingTimeInterval(-1), low)
    }

    static func dayTitle(_ day: Date, zone: TimeZone) -> String {
        day.formatted(Date.FormatStyle(timeZone: zone).weekday(.abbreviated).day())
    }

    static func hourTitle(_ hour: Int, zone: TimeZone, on day: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let date = calendar.date(byAdding: .hour, value: hour, to: calendar.startOfDay(for: day)) ?? day
        return date.formatted(Date.FormatStyle(timeZone: zone).hour())
    }

    static let startChoices = Array(5...12)
    static let endChoices = Array(13...22)

    static func choices(_ base: [Int], including current: Int) -> [Int] {
        base.contains(current) ? base : (base + [current]).sorted()
    }
}

private struct RowFrames: PreferenceKey {
    static let defaultValue: [Date: CGRect] = [:]
    static func reduce(value: inout [Date: CGRect], nextValue: () -> [Date: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// A press-and-drag across the rows: where it began and the row the finger is on now.
private struct DragState: Equatable {
    let anchor: Int
    let current: Int
}

/// Free times for an email: pick the times offered, then put them in the draft.
struct AvailabilitySheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID
    @State private var day: Date?
    @State private var addsZone = false
    @State private var rowFrames: [Date: CGRect] = [:]
    @GestureState private var drag: DragState?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    private var sidebar: CalendarSidebarModel? { phone.environment.calendarSidebar }
    private var composer: ComposeSession? { phone.compose.sessions.first { $0.id == session } }

    var body: some View {
        NavigationStack {
            Group {
                if let sidebar { content(sidebar) } else { unavailable }
            }
            .background(theme.window)
            .navigationTitle("Suggested times")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .sheet(isPresented: $addsZone) { zoneSheet }
        }
        .calendarToasts(phone)
        .task { await find() }
    }

    private var unavailable: some View {
        EditorMessage(title: String(localized: "No calendar here"),
                      detail: String(localized: "Connect Google Calendar in Settings."), close: { dismiss() })
    }

    // MARK: Finding

    private func find() async {
        guard let sidebar else { return }
        let context = sidebar.availabilityContext(for: composer)
        if sidebar.suggestion == nil || sidebar.staleReason(for: context) != nil || sidebar.isForAnotherConversation(context) {
            if sidebar.isForAnotherConversation(context) { sidebar.clearSuggestion() }
            _ = await sidebar.suggestTimes(for: context)
        }
        day = sidebar.suggestion?.offered.first?.start
    }

    // MARK: Content

    private func content(_ sidebar: CalendarSidebarModel) -> some View {
        let live = sidebar.availabilityContext(for: composer)
        let stale = sidebar.staleReason(for: live)
        let inserted = sidebar.hasInsertedAvailability(in: composer)
        return ScrollView {
            VStack(alignment: .leading, spacing: theme.tokens.space4) {
                zones(sidebar)
                options(sidebar, live: live)
                if let suggestion = sidebar.suggestion {
                    picker(sidebar, suggestion)
                    preview(sidebar, suggestion).opacity(stale == nil ? 1 : 0.5)
                    checked(sidebar, suggestion, live: live)
                    if let stale { staleLine(sidebar, stale, live: live) }
                } else if sidebar.isSuggesting {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 80)
                }
                if let note = sidebar.suggestionNote {
                    Text(verbatim: note).font(theme.snippet).foregroundStyle(theme.textWarning)
                        .accessibilityIdentifier("availability.note")
                }
                if inserted, let composer { insertedLine(sidebar, composer) }
                actions(sidebar, live: live, inserted: inserted)
            }
            .padding(theme.tokens.space4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("availability")
    }

    // MARK: Zones

    private func zones(_ sidebar: CalendarSidebarModel) -> some View {
        let zones = sidebar.availabilityZones
        let at = sidebar.suggestion?.offered.first?.start ?? sidebar.now()
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: theme.tokens.space2) {
                ForEach(zones, id: \.identifier) { zone in
                    let short = CalendarAvailability.abbreviation(zone, at: at)
                    let city = CalendarSidebarModel.zoneCity(zone.identifier)
                    HStack(spacing: theme.tokens.space1) {
                        Text(verbatim: short).font(theme.chip).foregroundStyle(theme.textPrimary)
                        if zones.count > 1 {
                            Button { Task { await sidebar.removeAvailabilityZone(zone.identifier) } } label: {
                                Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(theme.textTertiary).frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("Remove \(city)")
                        }
                    }
                    .padding(.leading, theme.tokens.space3)
                    .padding(.trailing, zones.count > 1 ? 0 : theme.tokens.space3)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(theme.sunken))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("\(city), \(short)")
                }
                Button { addsZone = true } label: {
                    Label("Zone", systemImage: "plus").font(theme.chip).frame(minHeight: 44)
                        .padding(.horizontal, theme.tokens.space3)
                        .background(Capsule().fill(theme.sunken))
                }
                .accessibilityLabel("Add a time zone")
                .accessibilityIdentifier("availability.addZone")
            }
        }
        .accessibilityIdentifier("availability.zones")
    }

    private var zoneSheet: some View {
        NavigationStack {
            TimeZonePicker(title: String(localized: "Add a time zone"),
                           chosen: Set(sidebar?.availabilityZones.map(\.identifier) ?? []), allowsRepeats: false) { identifier in
                addsZone = false
                Task { await sidebar?.addAvailabilityZone(identifier) }
            }
            .navigationTitle("Time zone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { addsZone = false } } }
        }
    }

    // MARK: Options

    private func options(_ sidebar: CalendarSidebarModel, live: CalendarSidebarModel.AvailabilityContext) -> some View {
        let options = sidebar.shownAvailabilityOptions
        let zone = sidebar.timeZone
        let on = day ?? sidebar.now()
        return VStack(alignment: .leading, spacing: theme.tokens.space2) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: theme.tokens.space2) {
                    menu(String(localized: "\(options.minutes) min"), label: String(localized: "Meeting length"),
                         id: "availability.length") {
                        Picker("Length", selection: Binding(get: { options.minutes },
                                                            set: { value in Task { await sidebar.setAvailabilityMinutes(value) } })) {
                            ForEach(CalendarAvailability.Options.minuteChoices, id: \.self) { Text("\($0) min").tag($0) }
                        }
                    }
                    menu(String(localized: "\(options.days) days"), label: String(localized: "Working days ahead"),
                         id: "availability.days") {
                        Picker("Days", selection: Binding(get: { options.days },
                                                          set: { value in Task { await sidebar.setAvailabilityDays(value) } })) {
                            ForEach(AvailabilityGrid.choices(CalendarAvailability.Options.dayChoices, including: options.days),
                                    id: \.self) { Text("Next \($0) days").tag($0) }
                        }
                    }
                    menu(AvailabilityGrid.hourTitle(options.startHour, zone: zone, on: on) + " – "
                         + AvailabilityGrid.hourTitle(options.endHour, zone: zone, on: on),
                         label: String(localized: "Working hours"), id: "availability.hours") {
                        Picker("Starts", selection: Binding(get: { options.startHour }, set: { value in
                            Task { await sidebar.setAvailabilityHours(start: value, end: max(options.endHour, value + 1)) }
                        })) {
                            ForEach(AvailabilityGrid.choices(AvailabilityGrid.startChoices, including: options.startHour),
                                    id: \.self) { Text(AvailabilityGrid.hourTitle($0, zone: zone, on: on)).tag($0) }
                        }
                        Picker("Ends", selection: Binding(get: { options.endHour }, set: { value in
                            Task { await sidebar.setAvailabilityHours(start: min(options.startHour, value - 1), end: value) }
                        })) {
                            ForEach(AvailabilityGrid.choices(AvailabilityGrid.endChoices, including: options.endHour),
                                    id: \.self) { Text(AvailabilityGrid.hourTitle($0, zone: zone, on: on)).tag($0) }
                        }
                    }
                }
            }
            Toggle("Ranges", isOn: Binding(get: { options.ranges },
                                           set: { on in Task { await sidebar.setAvailabilityRanges(on) } }))
                .font(theme.body).frame(minHeight: 44).accessibilityIdentifier("availability.ranges")
            Toggle("Ignore conflicts", isOn: Binding(
                get: { sidebar.ignoreConflictsSetting.value },
                set: { on in Task { await sidebar.ignoreConflictsSetting.set(on); _ = await sidebar.suggestTimes(for: live) } }))
                .font(theme.body).frame(minHeight: 44).accessibilityIdentifier("availability.ignoreConflicts")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("availability.options")
    }

    private func menu<Items: View>(_ title: String, label: String, id: String,
                                   @ViewBuilder items: () -> Items) -> some View {
        Menu {
            items().pickerStyle(.inline)
        } label: {
            Text(verbatim: title).font(theme.chip).foregroundStyle(theme.textPrimary)
                .padding(.horizontal, theme.tokens.space3).frame(minHeight: 44)
                .background(Capsule().fill(theme.sunken))
        }
        .accessibilityLabel(label)
        .accessibilityValue(title)
        .accessibilityIdentifier(id)
    }

    // MARK: Picking times on a day

    private func picker(_ sidebar: CalendarSidebarModel, _ suggestion: CalendarAvailability) -> some View {
        let calendar = CalendarDateMentions.calendar(sidebar.timeZone)
        let days = CalendarAvailability.days(from: sidebar.now(), calendar: calendar, options: sidebar.shownAvailabilityOptions)
        let shown = day.flatMap { current in days.first { calendar.isDate($0, inSameDayAs: current) } } ?? days.first
        return VStack(alignment: .leading, spacing: theme.tokens.space2) {
            Text("Tap a time to offer or remove it, or press and drag across times. Nothing is added to your calendar.")
                .font(theme.caption).foregroundStyle(theme.textTertiary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: theme.tokens.space2) {
                    ForEach(days, id: \.self) { candidate in
                        let selected = shown.map { calendar.isDate($0, inSameDayAs: candidate) } ?? false
                        Button { day = candidate } label: {
                            Text(verbatim: AvailabilityGrid.dayTitle(candidate, zone: sidebar.timeZone)).font(theme.chip)
                                .foregroundStyle(selected ? theme.onAccent : theme.textPrimary)
                                .padding(.horizontal, theme.tokens.space3).frame(minHeight: 44)
                                .background(Capsule().fill(selected ? theme.accent : theme.sunken))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            if let shown {
                let rows = AvailabilityGrid.rows(day: shown, options: sidebar.shownAvailabilityOptions,
                                                 offered: suggestion.offered, zone: sidebar.timeZone)
                let previewed = drag.flatMap { dragRange($0) }
                VStack(spacing: 2) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        let text = row.start.formatted(Date.FormatStyle(timeZone: sidebar.timeZone).hour().minute())
                        Button { sidebar.toggleOffered(at: row.start) } label: {
                            HStack {
                                Text(verbatim: text).font(theme.snippet)
                                    .foregroundStyle(row.isOffered ? theme.textSuccess : theme.textSecondary)
                                Spacer()
                                if row.isOffered {
                                    Image(systemName: "checkmark").foregroundStyle(theme.textSuccess).accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, theme.tokens.space3)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD, style: .continuous)
                                .fill(row.isOffered ? theme.accentSubtle : theme.sunken))
                            .overlay(RoundedRectangle(cornerRadius: theme.tokens.radiusMD, style: .continuous)
                                .stroke(theme.accent, lineWidth: previewed?.contains(index) == true ? 2 : 0))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: RowFrames.self,
                                                   value: [row.start: proxy.frame(in: .named(Self.gridSpace))])
                        })
                        .accessibilityLabel(text)
                        .accessibilityValue(row.isOffered ? String(localized: "Offered") : String(localized: "Not offered"))
                        .accessibilityHint(row.isOffered ? String(localized: "Removes this time") : String(localized: "Offers this time"))
                    }
                }
                .coordinateSpace(name: Self.gridSpace)
                .onPreferenceChange(RowFrames.self) { rowFrames = $0 }
                .simultaneousGesture(dragGesture(sidebar, rows: rows))
                .accessibilityIdentifier("availability.grid")
            }
        }
    }

    // MARK: Press and drag

    private static let gridSpace = "availability.gridSpace"

    private func orderedFrames(_ rows: [AvailabilityGrid.Row]) -> [CGRect]? {
        let frames = rows.compactMap { rowFrames[$0.start] }
        return frames.count == rows.count ? frames : nil
    }

    private func dragRange(_ state: DragState) -> ClosedRange<Int> {
        min(state.anchor, state.current)...max(state.anchor, state.current)
    }

    // Why: a press first, so a plain swipe still scrolls the page and a tap still toggles one row
    private func dragGesture(_ sidebar: CalendarSidebarModel, rows: [AvailabilityGrid.Row]) -> some Gesture {
        let frames = orderedFrames(rows)
        func state(_ value: SequenceGesture<LongPressGesture, DragGesture>.Value) -> DragState? {
            guard let frames, case .second(true, let moving?) = value,
                  let anchor = AvailabilityGrid.rowIndex(at: moving.startLocation.y, frames: frames),
                  let current = AvailabilityGrid.rowIndex(at: moving.location.y, frames: frames) else { return nil }
            return DragState(anchor: anchor, current: current)
        }
        let step = max(min(sidebar.shownAvailabilityOptions.step, 30 * 60), 15 * 60)
        return LongPressGesture(minimumDuration: 0.25)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.gridSpace)))
            .updating($drag) { value, current, _ in current = state(value) }
            .onEnded { value in
                guard let reached = state(value),
                      let span = AvailabilityGrid.dragSpan(anchor: reached.anchor, current: reached.current, rows: rows,
                                                           step: step) else { return }
                sidebar.dragOffered(from: span.from, to: span.to)
            }
    }

    // MARK: Text, checked line and stale line

    private func preview(_ sidebar: CalendarSidebarModel, _ suggestion: CalendarAvailability) -> some View {
        let zones = sidebar.availabilityZones
        let lines = suggestion.lines(zones: zones)
        return VStack(alignment: .leading, spacing: theme.tokens.space1) {
            Text(suggestion.intro(zones: zones))
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space2) {
                    Text(verbatim: "•").accessibilityHidden(true)
                    Text(verbatim: line)
                }
            }
            if lines.isEmpty {
                Text("No times chosen. Tap a time to add one.").foregroundStyle(theme.textTertiary)
            }
        }
        .font(theme.snippet).foregroundStyle(theme.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(theme.tokens.space3)
        .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD, style: .continuous).stroke(theme.hairline))
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("availability.text")
    }

    private func checked(_ sidebar: CalendarSidebarModel, _ suggestion: CalendarAvailability,
                         live: CalendarSidebarModel.AvailabilityContext) -> some View {
        let old = sidebar.isOutOfDate(suggestion)
        return HStack(alignment: .firstTextBaseline) {
            Text(verbatim: sidebar.checkedText(suggestion)).font(theme.caption)
                .foregroundStyle(old ? theme.textWarning : theme.textTertiary)
            if old, !sidebar.isSuggesting {
                Button("Update") { Task { _ = await sidebar.suggestTimes(for: live) } }
                    .font(theme.caption).frame(minHeight: 44).accessibilityIdentifier("availability.refresh")
            }
        }
    }

    private func staleLine(_ sidebar: CalendarSidebarModel, _ stale: CalendarSidebarModel.StaleReason,
                           live: CalendarSidebarModel.AvailabilityContext) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space2) {
            Image(systemName: "clock.arrow.circlepath").accessibilityHidden(true)
            Text(sidebar.isSuggesting ? String(localized: "Finding times again…") : stale.text)
            if !sidebar.isSuggesting {
                Button("Update") { Task { _ = await sidebar.suggestTimes(for: live) } }
                    .frame(minHeight: 44).accessibilityIdentifier("availability.update")
            }
        }
        .font(theme.caption).foregroundStyle(theme.textWarning)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("availability.stale")
    }

    // MARK: Actions

    private func insertedLine(_ sidebar: CalendarSidebarModel, _ composer: ComposeSession) -> some View {
        HStack {
            Label("In your draft", systemImage: "checkmark.circle.fill").font(theme.snippet)
                .foregroundStyle(theme.textSuccess)
            Spacer(minLength: 0)
            Button("Replace") { Task { if await sidebar.insertAvailability(into: composer) { dismiss() } } }
                .frame(minHeight: 44).accessibilityIdentifier("availability.replace")
            Button("Remove") { _ = sidebar.removeInsertedAvailability(from: composer) }
                .frame(minHeight: 44).accessibilityIdentifier("availability.remove")
        }
        .font(theme.snippet)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("availability.inserted")
    }

    private func actions(_ sidebar: CalendarSidebarModel, live: CalendarSidebarModel.AvailabilityContext,
                         inserted: Bool) -> some View {
        VStack(spacing: theme.tokens.space2) {
            if let composer, !inserted {
                Button {
                    Task { if await sidebar.insertAvailability(into: composer) { dismiss() } }
                } label: {
                    Text("Insert in draft").font(theme.bodyStrong).foregroundStyle(theme.onAccent)
                        .frame(maxWidth: .infinity, minHeight: 44).background(Capsule().fill(theme.accent))
                }
                .buttonStyle(.plain)
                .disabled(sidebar.isSuggesting)
                .accessibilityIdentifier("availability.insert")
            }
            HStack(spacing: theme.tokens.space2) {
                Button { copy(sidebar) } label: {
                    Text("Copy").font(theme.body).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(sidebar.suggestion == nil)
                .accessibilityIdentifier("availability.copy")
                Button { Task { _ = await sidebar.suggestTimes(for: live, others: true) } } label: {
                    Text("Other times").font(theme.body).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(sidebar.isSuggesting)
                .accessibilityIdentifier("availability.other")
            }
        }
    }

    private func copy(_ sidebar: CalendarSidebarModel) {
        guard let suggestion = sidebar.suggestion else { return }
        let zones = sidebar.availabilityZones
        guard let text = suggestion.text(zones: zones), let html = suggestion.html(zones: zones) else { return }
        UIPasteboard.general.items = [["public.utf8-plain-text": text, "public.html": html]]
        phone.notices.post(String(localized: "Copied the times."), duration: NoticeCenter.infoDuration)
    }
}
