import MailActions
import MailFeatures
import MailModel
import SwiftUI

/// Presets, a typed time and a custom date and time for Remind me and send later.
struct TimePickerSheet: View {
    let phone: PhoneMail
    let request: PhoneTimePickRequest
    @State private var model: TimePickerModel?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let model {
                TimePickerContent(model: model, onClose: { close(model) })
                    .onChange(of: model.isClosed) { _, closed in if closed { dismiss() } }
                    .task { await model.load(from: phone.environment.data) }
                    .onDisappear { close(model) }
            } else {
                Color.clear
            }
        }
        .onAppear { if model == nil { model = adoptOrMake() } }
    }

    private func close(_ model: TimePickerModel) {
        model.close()
        release(model)
    }

    private func release(_ model: TimePickerModel) {
        let overlays = phone.environment.overlays
        if case .time(let shown) = overlays.overlay, shown === model { overlays.overlay = .none }
    }

    private func adoptOrMake() -> TimePickerModel {
        let overlays = phone.environment.overlays
        if let prepared = request.model {
            if case .time(let shown) = overlays.overlay, shown === prepared { overlays.overlay = .none }
            return prepared
        }
        let made = TimePickerModel(
            kind: request.purpose.kind, targets: request.threads,
            presets: TimePresets(timeZone: overlays.timeZone, defaults: overlays.timeDefaults),
            locale: overlays.locale, now: overlays.now) { choice in apply(choice) }
        if let only = request.onlyIfNoReply { made.onlyIfNoReply = only }
        return made
    }

    private func apply(_ choice: TimeChoice) {
        if let onChoose = request.onChoose {
            onChoose(choice)
            return
        }
        let registry = phone.environment.actions
        let router = phone.router
        switch (request.purpose, choice) {
        case (.remind, .at(let date, let kind)):
            // Why: one conversation can take "only if no one replies"; several get a plain reminder each
            if request.threads.count == 1, let thread = request.threads.first {
                registry.threadActions?.remindPicked(thread, at: date, kind: kind, host: router)
            } else {
                registry.threadActions?.remind(request.threads, at: date, host: router)
            }
        case (.remind, .clearReminder):
            guard let first = request.threads.first else { return }
            var context = phone.context(for: first)
            context.selection = request.threads
            context.targets.anySnoozed = true
            context.targets.anyReminder = true
            registry.perform(.unsnooze, source: .palette, host: router, context: context)
        default:
            break
        }
    }
}

private struct TimePickerContent: View {
    @Bindable var model: TimePickerModel
    let onClose: () -> Void
    @State private var picked = Date()
    @FocusState private var typing: Bool
    @Environment(\.touch) private var theme

    var body: some View {
        PickerChrome(title: model.title, onClose: onClose, trailing: {
            if model.datePick != nil {
                Button("Set") { setCustom() }.fontWeight(.semibold)
            }
        }, content: {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.tokens.space4) {
                    if model.datePick == nil {
                        current
                        field
                        list
                        if model.offersOnlyIfNoReply {
                            Toggle(TimePickerModel.onlyIfNoReplyLabel, isOn: $model.onlyIfNoReply)
                                .font(theme.body)
                                .padding(.horizontal, theme.tokens.space5)
                                .frame(minHeight: 54)
                                .cardSurface()
                        }
                        Text(footer).font(theme.date).foregroundStyle(theme.textTertiary)
                    } else {
                        if let line = model.currentLine {
                            Text(line).font(theme.snippet).foregroundStyle(theme.textSecondary)
                        }
                        custom
                    }
                }
                .padding(.horizontal, theme.tokens.space4)
                .padding(.top, theme.tokens.space3)
                .padding(.bottom, theme.tokens.space8)
            }
            // Why: the sheet's rounded bottom corner overlaps the last card unless the scroll content clears it
            .contentMargins(.bottom, theme.tokens.space6, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
        })
    }

    private var footer: String {
        switch model.kind {
        case .remind: model.footer
        case .sendLater: "Goes out at that time."
        }
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            HStack(spacing: theme.tokens.space2) {
                Image(systemName: "text.cursor").foregroundStyle(theme.textTertiary).accessibilityHidden(true)
                TextField("", text: $model.text, prompt: Text(model.placeholder).foregroundStyle(theme.textTertiary))
                    .font(theme.body)
                    .foregroundStyle(theme.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($typing)
                    .onSubmit { model.confirm() }
                    .accessibilityLabel("Type a time")
            }
            .padding(.horizontal, theme.tokens.space5)
            .frame(minHeight: 48)
            .cardSurface()
            if let hint = model.hint {
                Text(hint).font(theme.date).foregroundStyle(theme.textWarning).padding(.horizontal, theme.tokens.space2)
            }
        }
    }

    private var cancelRow: TimePickerModel.Row? { model.rows.first { $0.kind == .clearReminder } }

    /// The current reminder and "Cancel reminder" lead the sheet so they are seen before the presets.
    @ViewBuilder
    private var current: some View {
        let line = model.currentLine
        let cancel = cancelRow
        if line != nil || cancel != nil {
            VStack(spacing: 0) {
                if let line {
                    HStack(spacing: theme.tokens.space3) {
                        Image(systemName: "bell.fill").font(theme.date).foregroundStyle(theme.textWarning)
                            .accessibilityHidden(true)
                        Text(line).font(theme.body).foregroundStyle(theme.textPrimary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, theme.tokens.space5)
                    .frame(minHeight: 48)
                    .accessibilityElement(children: .combine)
                }
                if line != nil, cancel != nil { PickerRowSeparator() }
                if let cancel {
                    Button { model.choose(cancel) } label: { rowLabel(cancel) }
                        .buttonStyle(.plain)
                }
            }
            .cardSurface()
        }
    }

    private var list: some View {
        let rows = model.rows.filter { $0.kind != .clearReminder }
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                Button { model.choose(row) } label: { rowLabel(row) }
                    .buttonStyle(.plain)
                if index < rows.count - 1 { PickerRowSeparator() }
            }
        }
        .cardSurface()
    }

    private func rowLabel(_ row: TimePickerModel.Row) -> some View {
        HStack(spacing: theme.tokens.space3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(theme.body).foregroundStyle(row.kind == .clearReminder ? theme.textDanger : theme.textPrimary)
                if case .parsed = row.kind, let detail = row.detail {
                    Text(detail).font(theme.date).foregroundStyle(theme.textSecondary)
                }
            }
            Spacer(minLength: theme.tokens.space3)
            if row.kind == .pickDate {
                Image(systemName: "chevron.right").font(theme.date).foregroundStyle(theme.textTertiary)
                    .accessibilityHidden(true)
            } else if let detail = row.detail, !isParsed(row) {
                Text(detail).font(theme.body).foregroundStyle(theme.textSecondary)
            }
        }
        .padding(.horizontal, theme.tokens.space5)
        .frame(minHeight: 54)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func isParsed(_ row: TimePickerModel.Row) -> Bool {
        if case .parsed = row.kind { true } else { false }
    }

    private var custom: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space3) {
            DatePicker("Date and time", selection: $picked, in: model.todayStart..., displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.graphical)
                .environment(\.timeZone, model.timeZone)
                .labelsHidden()
                .onAppear { picked = initialPick() }
            if let error = model.datePickError {
                Text(error).font(theme.date).foregroundStyle(theme.textWarning)
            }
            if model.offersOnlyIfNoReply {
                Toggle(TimePickerModel.onlyIfNoReplyLabel, isOn: $model.onlyIfNoReply)
                    .font(theme.body)
                    .padding(.horizontal, theme.tokens.space5)
                    .frame(minHeight: 54)
                    .cardSurface()
            }
            Button("Back to times") { model.closeDatePick() }
                .font(theme.body)
                .frame(minHeight: 44)
        }
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = model.timeZone
        return calendar
    }

    private func initialPick() -> Date {
        guard let pick = model.datePick else { return Date() }
        let parts = pick.timeText.split(separator: ":").compactMap { Int($0) }
        let hour = parts.first ?? 8
        let minute = parts.count > 1 ? parts[1] : 0
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: pick.day) ?? pick.day
    }

    private func setCustom() {
        let calendar = calendar
        let parts = calendar.dateComponents([.hour, .minute], from: picked)
        model.selectDay(calendar.startOfDay(for: picked))
        model.setTimeText(String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0))
        model.confirm()
    }
}
