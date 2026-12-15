import MailFeatures
import MailModel
import SwiftUI

/// The calendar: agenda, day, 3 days and month in portrait, seven days when the phone is held sideways.
struct CalendarScreen: View {
    let phone: PhoneMail
    @State private var layout: PhoneCalendarLayout
    @State private var selectedDay = Date()
    @State private var isLandscape = false
    @State private var clock = Date()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.touch) private var theme
    private let store: PhoneCalendarLayoutStore

    init(phone: PhoneMail, store: PhoneCalendarLayoutStore = PhoneCalendarLayoutStore()) {
        self.phone = phone
        self.store = store
        _layout = State(initialValue: store.layout)
    }

    private var effective: PhoneCalendarLayout { PhoneCalendarLayout.effective(layout, isLandscape: isLandscape) }

    var body: some View {
        let window = phone.environment.calendarWindow
        let connection = PhoneCalendarConnection.model(for: phone)
        let needsConnection = connection.needsPhoneConnection
        NavigationStack {
            content(window: window, connection: connection, needsConnection: needsConnection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.window)
                .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isLandscape = $0 }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar(window: window) }
        }
        .calendarToasts(phone)
        .task(id: window == nil) { if let window { await window.open(effective.modelKind) } }
        .task(id: needsConnection) { if !needsConnection, let window { await window.refresh() } }
        .task { await refreshLoop(window) }
        .onChange(of: effective) { _, next in
            guard let window else { return }
            Task { await window.show(day: window.focusDay, as: next.modelKind) }
        }
        .onChange(of: layout) { _, next in store.layout = next }
        .onChange(of: window?.period) { _, _ in if let window { selectedDay = window.focusDay } }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, let window else { return }
            Task { await window.windowDidBecomeKey() }
        }
        .onAppear { OrientationPolicy.setAllowsLandscape(true) }
        .onDisappear {
            OrientationPolicy.setAllowsLandscape(false)
            window?.stepAside()
        }
        .accessibilityIdentifier("calendar.screen")
    }

    // MARK: Content

    @ViewBuilder
    private func content(window: CalendarWindowModel?, connection: CalendarSettingsModel,
                         needsConnection: Bool) -> some View {
        let state = CalendarScreenState.resolve(hasWindow: window != nil, needsConnection: needsConnection,
                                                load: window?.state ?? .idle, hasEvents: !(window?.events.isEmpty ?? true))
        switch state {
        case .unavailable:
            message(String(localized: "No calendar here"), detail: String(localized: "Connect Google Calendar in Settings."))
        case .notConnected:
            ScrollView { CalendarConnectContent(phone: phone).padding(theme.tokens.space4) }
        case .loading:
            ProgressView().controlSize(.large)
        case .failed(let text):
            VStack(spacing: theme.tokens.space3) {
                message(String(localized: "Couldn't read the calendar"), detail: text)
                if let window { Button("Try again") { Task { await window.refresh() } }.buttonStyle(.borderedProminent) }
            }
        case .ready:
            if let window { ready(window) }
        }
    }

    private func ready(_ window: CalendarWindowModel) -> some View {
        _ = clock
        let presentation = PhoneCalendarPresentation(events: window.shownEvents, period: window.period,
                                                     calendar: window.calendar, now: window.now(),
                                                     colorIndex: { window.colorIndex(for: $0) })
        return VStack(spacing: 0) {
            if let note = window.note {
                Text(note)
                    .font(theme.snippet)
                    .foregroundStyle(theme.textWarning)
                    .padding(.horizontal, theme.gutter)
                    .padding(.vertical, theme.tokens.space2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.warningSubtle)
            }
            Group {
                switch effective {
                case .agenda:
                    CalendarAgendaView(presentation: presentation, select: open)
                case .day, .threeDays, .week:
                    CalendarDayGridView(presentation: presentation, select: open, createAt: create)
                case .month:
                    CalendarMonthGridView(presentation: presentation, selectedDay: $selectedDay, select: open)
                }
            }
            .refreshable { await window.refresh() }
            .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { value in
                guard let step = Self.pageStep(for: value.translation) else { return }
                Task { await window.move(by: step) }
            })
        }
        .toolbarTitleDisplayMode(.inline)
        .navigationTitle(presentation.title(for: effective))
    }

    private func message(_ title: String, detail: String) -> some View {
        VStack(spacing: theme.tokens.space2) {
            Text(title).font(theme.headline).foregroundStyle(theme.textPrimary)
            Text(detail).font(theme.snippet).foregroundStyle(theme.textSecondary).multilineTextAlignment(.center)
        }
        .padding(theme.tokens.space8)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private func toolbar(window: CalendarWindowModel?) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Close") { phone.dismiss(.calendar) }
        }
        if let window {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("View", selection: $layout) {
                        ForEach(PhoneCalendarLayout.portraitChoices) { choice in
                            Label(choice.title, systemImage: choice.systemImage).tag(choice)
                        }
                    }
                } label: {
                    Label("View", systemImage: effective.systemImage)
                }
                Button { phone.presentNested(.calendarSources) } label: {
                    Label("Calendars", systemImage: "calendar.badge.checkmark")
                }
                Button { create(at: nil, window: window) } label: {
                    Label("New event", systemImage: "plus")
                }
                .accessibilityIdentifier("calendar.new")
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button { Task { await window.move(by: -1) } } label: { Label("Previous", systemImage: "chevron.left") }
                Spacer()
                Button("Today") { Task { await window.goToToday() } }
                Spacer()
                Button { Task { await window.move(by: 1) } } label: { Label("Next", systemImage: "chevron.right") }
            }
        }
    }

    // MARK: Actions

    /// A horizontal swipe pages; mostly vertical or short drags (scrolling) do not.
    static func pageStep(for translation: CGSize) -> Int? {
        guard abs(translation.width) > 60, abs(translation.width) > abs(translation.height) * 1.5 else { return nil }
        return translation.width < 0 ? 1 : -1
    }

    private func open(_ event: CalendarEvent) {
        phone.presentNested(.eventDetail(PhoneEventRef(eventID: event.copyKey, calendarKey: event.account, day: nil)))
    }

    private func create(_ start: Date) {
        phone.presentNested(.eventEditor(PhoneEventEditorRoute(eventID: nil, start: start)))
    }

    private func create(at start: Date?, window: CalendarWindowModel) {
        let when = start ?? PhoneCalendarPresentation.newEventStart(now: window.now(), focusDay: window.focusDay,
                                                                    period: window.period, calendar: window.calendar)
        create(when)
    }

    private func refreshLoop(_ window: CalendarWindowModel?) async {
        guard let window else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(CalendarRefreshSchedule.interval))
            guard !Task.isCancelled else { return }
            clock = window.now()
            await window.tick()
        }
    }
}
