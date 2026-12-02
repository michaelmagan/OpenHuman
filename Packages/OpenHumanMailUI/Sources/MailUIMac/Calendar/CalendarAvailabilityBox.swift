import AppKit
import MailFeatures
import MailModel
import MailTheme
import MailUI
import SwiftUI

// The free times found for an email: the zones they are written in, a few options, the text as it goes in, and
// what can be done with it. The times themselves are changed on the day view above.
struct CalendarAvailabilityBox: View {
    @Bindable var model: CalendarSidebarModel
    let suggestion: CalendarAvailability
    let composer: ComposeSession?
    @Environment(\.theme) private var theme

    var body: some View {
        let live = model.availabilityContext(for: composer)
        let stale = model.staleReason(for: live)
        let inserted = model.hasInsertedAvailability(in: composer)
        let zones = model.availabilityZones
        VStack(alignment: .leading, spacing: theme.space3) {
            HStack(alignment: .center, spacing: theme.space2) {
                Text("Suggested times").themeFont(theme.typeLabel).foregroundStyle(theme.textTertiary.color)
                Spacer(minLength: 0)
                if model.isSuggesting { ProgressView().controlSize(.mini) }
                CalendarHeaderGlyph(symbol: "xmark", help: "Clear the suggested times", label: "Clear the suggested times") {
                    model.clearSuggestion()
                }
                .accessibilityIdentifier("calendar.suggestion.clear")
            }
            CalendarAvailabilityZones(model: model, zones: zones, at: suggestion.offered.first?.start ?? suggestion.asOf)
            CalendarAvailabilityOptions(model: model)
            preview(zones: zones)
                .opacity(stale == nil ? 1 : 0.45)
                .animation(.easeOut(duration: 0.2), value: stale)
            checkedLine(live: live)
            if let stale { staleLine(stale, live: live) }
            Toggle("Ignore conflicts", isOn: Binding(
                get: { model.ignoreConflictsSetting.value },
                set: { on in Task { await model.ignoreConflictsSetting.set(on); await model.suggestTimes(for: live) } }))
                .accessibilityIdentifier("calendar.ignoreConflicts")
            if let note = model.suggestionNote {
                Text(note).themeFont(theme.typeCaption).foregroundStyle(theme.textWarning.color)
            }
            if inserted, let composer { insertedLine(composer, stale: stale != nil) }
            HStack(spacing: theme.space3) {
                Button("Copy") { copy(zones: zones) }
                    .help("Copies the times as formatted text and as plain text")
                    .accessibilityIdentifier("calendar.suggestion.copy")
                if let composer, !inserted {
                    Button("Insert in draft") { Task { await model.insertAvailability(into: composer) } }
                        .help("Puts the times in the open draft  ⇧⌘A")
                        .accessibilityIdentifier("calendar.insertAvailability")
                }
                Button("Other times") { Task { await model.suggestTimes(for: live, others: true) } }
                    .disabled(model.isSuggesting)
                    .help("Skips these times and offers the next free ones")
                    .accessibilityIdentifier("calendar.suggestion.other")
            }
            Text("Click or drag on the day to add or remove times. Nothing is added to your calendar.")
                .themeFont(theme.typeCaption).foregroundStyle(theme.textTertiary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(theme.space4)
        .background(RoundedRectangle(cornerRadius: theme.radiusLG).fill(theme.bgWindow.color))
        .overlay(RoundedRectangle(cornerRadius: theme.radiusLG)
            .strokeBorder(theme.borderHairline.color, lineWidth: theme.borderWidthHairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.suggestion")
    }

    // The text as the email shows it: the intro, then the list
    private func preview(zones: [TimeZone]) -> some View {
        let lines = suggestion.lines(zones: zones)
        return VStack(alignment: .leading, spacing: theme.space1) {
            Text(suggestion.intro(zones: zones))
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: theme.space2) {
                    Text(verbatim: "•").accessibilityHidden(true)
                    Text(verbatim: line).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, theme.space2)
            }
            if lines.isEmpty {
                Text("No times chosen. Click the day to add one.").foregroundStyle(theme.textTertiary.color)
            }
        }
        .themeFont(theme.typeMeta).foregroundStyle(theme.textPrimary.color)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("calendar.suggestion.text")
    }

    private func checkedLine(live: CalendarSidebarModel.AvailabilityContext) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let old = model.isOutOfDate(suggestion)
            HStack(alignment: .firstTextBaseline, spacing: theme.space2) {
                Text(model.checkedText(suggestion)).fixedSize(horizontal: false, vertical: true)
                if old, !model.isSuggesting {
                    Button("Update") { Task { await model.suggestTimes(for: live) } }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("calendar.suggestion.refresh")
                }
            }
            .themeFont(theme.typeCaption)
            .foregroundStyle((old ? theme.textWarning : theme.textTertiary).color)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("calendar.suggestion.checked")
        }
    }

    private func copy(zones: [TimeZone]) {
        guard let text = suggestion.text(zones: zones), let html = suggestion.html(zones: zones) else { return }
        CalendarAvailabilityCopy.write(text: text, html: html, to: .general)
    }

    private func staleLine(_ stale: CalendarSidebarModel.StaleReason,
                           live: CalendarSidebarModel.AvailabilityContext) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space2) {
            Image(systemName: "clock.arrow.circlepath").accessibilityHidden(true)
            Text(model.isSuggesting ? String(localized: "Finding times again…") : stale.text)
                .fixedSize(horizontal: false, vertical: true)
            if !model.isSuggesting {
                Button("Update") { Task { await model.suggestTimes(for: live) } }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("calendar.suggestion.update")
            }
        }
        .themeFont(theme.typeCaption)
        .foregroundStyle(theme.textWarning.color)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.suggestion.stale")
    }

    private func insertedLine(_ composer: ComposeSession, stale: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space3) {
            Label("In your draft", systemImage: "checkmark.circle.fill")
                .foregroundStyle(theme.textSuccess.color)
                .labelStyle(.titleAndIcon)
            Spacer(minLength: 0)
            Button("Replace") { Task { await model.insertAvailability(into: composer) } }
                .buttonStyle(.link)
                .help(stale ? "Puts the new times in place of the ones in the draft"
                            : "Puts these times in place of the ones in the draft")
                .accessibilityIdentifier("calendar.suggestion.replace")
            Button("Remove") { model.removeInsertedAvailability(from: composer) }
                .buttonStyle(.link)
                .help("Takes the times out of the draft. ⌘Z in the draft puts them back.")
                .accessibilityIdentifier("calendar.suggestion.remove")
        }
        .themeFont(theme.typeMeta)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.suggestion.inserted")
    }
}

enum CalendarAvailabilityCopy {
    // Formatted text for mail and documents, plain text for everything else
    static func write(text: String, html: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.declareTypes([.html, .string], owner: nil)
        pasteboard.setString(html, forType: .html)
        pasteboard.setString(text, forType: .string)
    }
}

// The zones the times are written in, each removable while another is left, and a search to add one
struct CalendarAvailabilityZones: View {
    @Bindable var model: CalendarSidebarModel
    let zones: [TimeZone]
    let at: Date
    @Environment(\.theme) private var theme
    @State private var adding = false

    var body: some View {
        HStack(spacing: theme.space2) {
            ForEach(zones, id: \.identifier) { zone in chip(zone) }
            Button { adding = true } label: {
                Label("Zone", systemImage: "plus").labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderless)
            .themeFont(theme.typeCaption)
            .help("Adds a time zone to the times")
            .accessibilityLabel("Add a time zone")
            .accessibilityIdentifier("calendar.suggestion.addZone")
            .popover(isPresented: $adding, arrowEdge: .bottom) {
                CalendarZoneSearch(chosen: Set(zones.map(\.identifier))) { identifier in
                    adding = false
                    Task { await model.addAvailabilityZone(identifier) }
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.suggestion.zones")
    }

    private func chip(_ zone: TimeZone) -> some View {
        let short = CalendarAvailability.abbreviation(zone, at: at)
        let city = CalendarSidebarModel.zoneCity(zone.identifier)
        return HStack(spacing: theme.space1) {
            Text(verbatim: short).fontWeight(.semibold)
            if zones.count > 1 {
                Button { Task { await model.removeAvailabilityZone(zone.identifier) } } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.textTertiary.color)
                .help("Removes \(city)")
                .accessibilityLabel("Remove \(city)")
            }
        }
        .themeFont(theme.typeCaption)
        .foregroundStyle(theme.textSecondary.color)
        .padding(.horizontal, theme.space2).padding(.vertical, 2)
        .background(Capsule().fill(theme.bgSunken.color))
        .help("\(city) (\(zone.identifier))")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(city), \(short)")
    }
}

struct CalendarZoneSearch: View {
    let chosen: Set<String>
    let pick: (String) -> Void
    @Environment(\.theme) private var theme
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        let matches = CalendarSidebarModel.zoneMatches(query).filter { !chosen.contains($0) }
        VStack(alignment: .leading, spacing: theme.space2) {
            TextField("City or time zone", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { if let first = matches.first { pick(first) } }
                .accessibilityIdentifier("calendar.zoneSearch.field")
            ForEach(matches, id: \.self) { identifier in
                Button { pick(identifier) } label: {
                    HStack(spacing: theme.space2) {
                        Text(verbatim: CalendarSidebarModel.zoneCity(identifier)).foregroundStyle(theme.textPrimary.color)
                        Spacer(minLength: theme.space3)
                        Text(verbatim: zoneDetail(identifier)).foregroundStyle(theme.textTertiary.color)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .themeFont(theme.typeMeta)
            }
            if !query.isEmpty, matches.isEmpty {
                Text("No matching time zone").themeFont(theme.typeMeta).foregroundStyle(theme.textTertiary.color)
            }
        }
        .padding(theme.space4)
        .frame(width: 260, alignment: .topLeading)
        .onAppear { focused = true }
        .accessibilityIdentifier("calendar.zoneSearch")
    }

    private func zoneDetail(_ identifier: String) -> String {
        guard let zone = TimeZone(identifier: identifier) else { return identifier }
        let region = identifier.split(separator: "/").first.map(String.init) ?? ""
        return [region, CalendarAvailability.abbreviation(zone, at: Date())].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// Meeting length, how many working days ahead, the working hours, and ranges instead of single times
struct CalendarAvailabilityOptions: View {
    @Bindable var model: CalendarSidebarModel
    @Environment(\.theme) private var theme

    var body: some View {
        let options = model.shownAvailabilityOptions
        VStack(alignment: .leading, spacing: theme.space1) {
            HStack(spacing: theme.space3) {
                Menu {
                    Picker("Length", selection: Binding(get: { options.minutes },
                                                        set: { value in Task { await model.setAvailabilityMinutes(value) } })) {
                        ForEach(CalendarAvailability.Options.minuteChoices, id: \.self) { Text("\($0) min").tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                } label: { Text("\(options.minutes) min") }
                .calendarQuietMenu()
                .help("How long the meeting is")
                .accessibilityLabel("Meeting length")
                .accessibilityIdentifier("calendar.suggestion.length")
                Menu {
                    Picker("Days", selection: Binding(get: { options.days },
                                                      set: { value in Task { await model.setAvailabilityDays(value) } })) {
                        ForEach(Self.dayChoices(including: options.days), id: \.self) { Text("Next \($0) days").tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                } label: { Text("\(options.days) days") }
                .calendarQuietMenu()
                .help("How many working days ahead")
                .accessibilityLabel("Working days ahead")
                .accessibilityIdentifier("calendar.suggestion.days")
                Spacer(minLength: 0)
            }
            HStack(spacing: theme.space3) {
                hoursMenu(options)
                Toggle("Ranges", isOn: Binding(get: { options.ranges },
                                               set: { on in Task { await model.setAvailabilityRanges(on) } }))
                    .help("Offers whole free stretches, such as 9 AM – 12 PM, and joins times that touch")
                    .accessibilityIdentifier("calendar.suggestion.ranges")
                Spacer(minLength: 0)
            }
        }
        .themeFont(theme.typeMeta)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.suggestion.options")
    }

    private func hoursMenu(_ options: CalendarAvailability.Options) -> some View {
        Menu {
            Picker("Starts", selection: Binding(get: { options.startHour }, set: { value in
                Task { await model.setAvailabilityHours(start: value, end: max(options.endHour, value + 1)) }
            })) {
                ForEach(Self.hours(5...12, including: options.startHour), id: \.self) { Text(hourText($0)).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Ends", selection: Binding(get: { options.endHour }, set: { value in
                Task { await model.setAvailabilityHours(start: min(options.startHour, value - 1), end: value) }
            })) {
                ForEach(Self.hours(13...22, including: options.endHour), id: \.self) { Text(hourText($0)).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Text(verbatim: hourText(options.startHour) + " – " + hourText(options.endHour))
        }
        .calendarQuietMenu()
        .help("Your working hours. The same as in Settings › Calendar.")
        .accessibilityLabel("Working hours")
        .accessibilityIdentifier("calendar.suggestion.hours")
    }

    static func hours(_ choices: ClosedRange<Int>, including current: Int) -> [Int] {
        choices.contains(current) ? Array(choices) : (Array(choices) + [current]).sorted()
    }

    static func dayChoices(including current: Int) -> [Int] {
        let choices = CalendarAvailability.Options.dayChoices
        return choices.contains(current) ? choices : (choices + [current]).sorted()
    }

    private func hourText(_ hour: Int) -> String {
        let calendar = CalendarDateMentions.calendar(model.timeZone)
        let day = calendar.startOfDay(for: model.now())
        let date = calendar.date(byAdding: .hour, value: hour, to: day) ?? day
        return date.formatted(Date.FormatStyle(timeZone: model.timeZone).hour())
    }
}
