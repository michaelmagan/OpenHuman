import Foundation
import MailFakes
import MailFeatures
import MailModel
import SwiftUI
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CalendarScreenStateTests {
    static let zone = TimeZone(identifier: "America/Los_Angeles")!
    static let now: Date = {
        var calendar = CalendarDateMentions.calendar(zone)
        calendar.firstWeekday = 1
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 12))!
    }()

    // MARK: Screen state

    @Test func screenStateFollowsConnectionAndLoad() {
        func state(window: Bool = true, connect: Bool = false, _ load: CalendarWindowModel.LoadState, events: Bool = false)
            -> CalendarScreenState {
            CalendarScreenState.resolve(hasWindow: window, needsConnection: connect, load: load, hasEvents: events)
        }
        #expect(state(window: false, .loaded) == .unavailable)
        #expect(state(connect: true, .loaded) == .notConnected)
        #expect(state(.idle) == .loading)
        #expect(state(.loading) == .loading)
        #expect(state(.loading, events: true) == .ready(isEmpty: false), "cached events show while reading")
        #expect(state(.failed("offline")) == .failed("offline"))
        #expect(state(.failed("offline"), events: true) == .ready(isEmpty: false))
        #expect(state(.loaded) == .ready(isEmpty: true))
        #expect(state(.loaded, events: true) == .ready(isEmpty: false))
    }

    // MARK: Connection rows

    @Test func rowStatesCoverEveryConnectionState() {
        func row(_ status: CalendarConnectionState.Status, writes: Bool = true, busy: Bool = false, problem: String? = nil,
                 error: String? = nil) -> CalendarConnectRowState {
            CalendarConnectRowState(account: "me@example.com",
                                    state: CalendarConnectionState(status: status, account: "me@example.com",
                                                                   canCreateEvents: writes, problem: problem),
                                    isBusy: busy, error: error)
        }
        #expect(row(.disconnected).phase == .off)
        #expect(row(.disconnected).connectTitle == "Connect")
        #expect(row(.connected).phase == .connected)
        #expect(row(.connected).canWrite)
        #expect(row(.connected).canDisconnect)
        #expect(row(.connected).connectTitle == nil)
        #expect(row(.connected, writes: false).phase == .readOnly)
        #expect(row(.connected, writes: false).note == CalendarConnectRowState.readOnlyText)
        #expect(row(.connected, writes: false).isConnected)
        #expect(row(.needsReconnect).phase == .needsReconnect)
        #expect(row(.needsReconnect).note == CalendarConnectRowState.reconnectText)
        #expect(row(.needsReconnect).connectTitle == "Reconnect")
        #expect(row(.disconnected, busy: true).phase == .connecting)
        #expect(row(.disconnected, busy: true).canCancel)
        #expect(row(.disconnected, busy: true).connectTitle == nil)
        #expect(row(.disconnected, error: "Connecting was cancelled. Nothing was stored.").note
                == "Connecting was cancelled. Nothing was stored.")
        #expect(row(.needsReconnect, problem: "Token revoked").note == "Token revoked")
        #expect(CalendarConnectRowState(account: "me@example.com", state: nil).phase == .off)
    }

    @Test func rowTextNeverMentionsTheMacOrABrowser() {
        let texts = [CalendarConnectRowState.reconnectText, CalendarConnectRowState.readOnlyText,
                     CalendarConnectRowState.signInText]
            + [CalendarConnectionState.Status.disconnected, .connected, .needsReconnect].map {
                CalendarConnectRowState(account: "a", state: CalendarConnectionState(status: $0, account: "a")).status
            }
        for text in texts {
            #expect(!text.contains("Mac"))
            #expect(!text.localizedCaseInsensitiveContains("browser"))
        }
    }

    @Test func connectionIsNeededOnlyWhenNoAccountHasOne() {
        func row(_ status: CalendarConnectionState.Status) -> CalendarConnectRowState {
            CalendarConnectRowState(account: "a", state: CalendarConnectionState(status: status, account: "a"))
        }
        #expect(!CalendarConnectRowState.needsConnection([]))
        #expect(CalendarConnectRowState.needsConnection([row(.disconnected)]))
        #expect(CalendarConnectRowState.needsConnection([row(.disconnected), row(.needsReconnect)]))
        #expect(!CalendarConnectRowState.needsConnection([row(.disconnected), row(.connected)]))
    }

    // MARK: Live models over the fakes

    private func phone(connection: FakeCalendarConnection?, calendar: FakeCalendar? = FakeCalendar.sample(now: CalendarScreenStateTests.now,
                                                                       timeZone: CalendarScreenStateTests.zone))
        -> PhoneMail {
        let environment = AppEnvironment.fake(corpus: .small, calendar: calendar, calendarConnection: connection)
        return PhoneMail(environment: environment, services: PhoneServices())
    }

    @Test func connectingAndTurningOffMoveTheRow() async {
        let connection = FakeCalendarConnection(account: "me@example.com", connected: false)
        let phone = phone(connection: connection)
        defer { withExtendedLifetime(phone) {} }
        let model = PhoneCalendarConnection.model(for: phone)
        #expect(model === PhoneCalendarConnection.model(for: phone), "one model per phone")
        await untilObserved { model.connection != nil }
        #expect(model.phoneRows.map(\.phase) == [.off])
        #expect(model.needsPhoneConnection)

        await model.setConnected(true)
        await untilObserved { model.phoneRows.first?.phase == .connected }
        #expect(connection.connectCalls == 1)
        #expect(!model.needsPhoneConnection)

        await model.setConnected(false)
        await untilObserved { model.phoneRows.first?.phase == .off }
        #expect(connection.disconnectCalls == 1)
    }

    @Test func aGrantWithoutWriteAccessReadsAsReadOnly() async {
        let connection = FakeCalendarConnection(account: "me@example.com", connected: true, grantsWrites: false)
        let phone = phone(connection: connection)
        defer { withExtendedLifetime(phone) {} }
        let model = PhoneCalendarConnection.model(for: phone)
        await untilObserved { model.connection != nil }
        #expect(model.phoneRows.map(\.phase) == [.readOnly])
        #expect(!model.needsPhoneConnection)
    }

    @Test func aRevokedTokenAsksToReconnect() async {
        let connection = FakeCalendarConnection(account: "me@example.com", connected: true)
        let phone = phone(connection: connection)
        defer { withExtendedLifetime(phone) {} }
        let model = PhoneCalendarConnection.model(for: phone)
        await untilObserved { model.phoneRows.first?.phase == .connected }
        connection.expire()
        await untilObserved { model.phoneRows.first?.phase == .needsReconnect }
        #expect(model.phoneRows.first?.note == CalendarConnectRowState.reconnectText)
        #expect(model.needsPhoneConnection)
    }

    @Test func aFailedConnectShowsItsReason() async {
        let connection = FakeCalendarConnection(account: "me@example.com", connected: false)
        connection.failure = "Google didn't answer."
        let phone = phone(connection: connection)
        defer { withExtendedLifetime(phone) {} }
        let model = PhoneCalendarConnection.model(for: phone)
        await untilObserved { model.connection != nil }
        await model.setConnected(true)
        #expect(model.phoneRows.first?.phase == .off)
        #expect(model.phoneRows.first?.note == "Google didn't answer.")
    }

    @Test func aBuildWithoutAConnectionNeverAsksToConnect() {
        let phone = phone(connection: nil)
        defer { withExtendedLifetime(phone) {} }
        let model = PhoneCalendarConnection.model(for: phone)
        #expect(model.phoneRows.isEmpty)
        #expect(!model.needsPhoneConnection)
    }

    // MARK: The window model on the phone

    @Test func theWindowLoadsEventsForTheFixedClockAndHidesASource() async throws {
        let phone = phone(connection: nil)
        let window = try #require(phone.environment.calendarWindow)
        window.timeZone = Self.zone
        window.firstWeekday = 1
        window.now = { Self.now }
        await window.open(.month)
        #expect(window.isOpen)
        #expect(window.state == .loaded)
        #expect(!window.events.isEmpty)

        let presentation = PhoneCalendarPresentation(events: window.shownEvents, period: window.period,
                                                     calendar: window.calendar, now: window.now(),
                                                     locale: Locale(identifier: "en_US"),
                                                     colorIndex: { window.colorIndex(for: $0) })
        let today = try #require(presentation.sections().first { $0.isToday })
        #expect(today.rows.contains { $0.event.id == "sample-0-a" })

        let source = try #require(window.sources.first)
        await window.setVisible(source.key, false)
        #expect(window.events.isEmpty, "a hidden source's events leave the screen")
        await window.setVisible(source.key, true)
        #expect(!window.events.isEmpty)

        window.stepAside()
        #expect(!window.isOpen)
    }

    @Test func switchingToTheSevenDayWeekKeepsTheFocusDay() async throws {
        let phone = phone(connection: nil)
        let window = try #require(phone.environment.calendarWindow)
        window.timeZone = Self.zone
        window.firstWeekday = 2
        window.now = { Self.now }
        await window.open(PhoneCalendarLayout.threeDays.modelKind)
        #expect(window.period.days.count == 3)
        await window.show(day: window.focusDay, as: PhoneCalendarLayout.week.modelKind)
        #expect(window.period.days.count == 7)
        #expect(window.period.contains(Self.now))
        #expect(window.calendar.component(.weekday, from: window.period.days[0]) == 2, "weeks start on the set first weekday")
    }

    // MARK: Hooks

    @Test func theFakeCalendarOnlyAppearsWithItsLaunchArgument() {
        #expect(CalendarEnvironment.fakeCalendar(arguments: []) == nil)
        #expect(CalendarEnvironment.fakeCalendar(arguments: ["-UseFakeCalendar"], now: Self.now, timeZone: Self.zone) != nil)
        #if DEBUG || OH_DEV_TOOLS
        #expect(CalendarFeature.tokenStore(arguments: ["-UseFakeCalendar"]) == nil)
        #endif
    }

    @Test func goingToTheBackgroundWithoutHeldWritesIsANoOp() async {
        let phone = phone(connection: nil)
        CalendarFeature.scenePhaseChanged(.background, phone: phone)
        CalendarFeature.scenePhaseChanged(.active, phone: phone)
        CalendarFeature.scenePhaseChanged(.background, phone: nil)
        #expect(phone.environment.calendarWindowIfStarted?.hasQuitWork != true)
    }
}
