import Foundation
import MailActions
import MailFeatures
import MailModel
import SwiftUI
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PhoneRoutingTests {
    @Test func presentingShowsTheDestinationInTheRootSlot() async {
        let phone = await loadedPhone()
        #expect(phone.sheet == nil)
        phone.present(.mailboxes)
        #expect(phone.sheet == .mailboxes)
        #expect(phone.isShowing(.mailboxes))
    }

    @Test func replacingADestinationDismissesFirstThenPresentsOnDismissal() async {
        let phone = await loadedPhone()
        phone.present(.mailboxes)
        phone.present(.calendar)
        #expect(phone.sheet == nil, "the old destination is dismissed before the new one is requested")
        phone.sheetDidDismiss()
        #expect(phone.sheet == .calendar)
        phone.sheetDidDismiss()
        #expect(phone.sheet == .calendar, "a second dismissal callback changes nothing")
    }

    @Test func presentingTheSameDestinationUpdatesItInPlace() async {
        let phone = await loadedPhone()
        phone.presentSettings()
        phone.presentSettings(page: .calendar)
        #expect(phone.sheet == .settings(.calendar))
    }

    @Test func dismissOnlyClosesTheMatchingKind() async {
        let phone = await loadedPhone()
        phone.present(.search)
        phone.dismiss(.mailboxes)
        #expect(phone.sheet == .search)
        phone.dismiss(.search)
        #expect(phone.sheet == nil)
    }

    @Test func dismissingTheRootClearsTheNestedSlotAndAnyQueuedDestination() async {
        let phone = await loadedPhone()
        phone.presentSettings()
        phone.presentNested(.feedback)
        phone.present(.calendar)
        #expect(phone.nestedSheet == nil)
        phone.dismissSheet()
        phone.sheetDidDismiss()
        #expect(phone.sheet == nil)
    }

    @Test func searchAndRemindUseTheSheetSlot() async throws {
        let phone = await loadedPhone()
        phone.openSearch()
        #expect(phone.sheet == .search)
        phone.closeSearch()
        #expect(phone.sheet == nil)

        let key = try #require(phone.list?.rows.first?.id)
        phone.askReminder(key)
        guard case .timePicker(let request)? = phone.sheet else {
            Issue.record("Remind me should open the time picker")
            return
        }
        #expect(request.purpose == .remind)
        #expect(request.threads == [key])
    }

    @Test func aSavedSnoozeSwipeOpensRemindMe() throws {
        let suite = "swipe-migration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("snooze", forKey: SwipePreferences.leadingKey)
        defaults.set("trash", forKey: SwipePreferences.trailingKey)
        let preferences = SwipePreferences(defaults: defaults)
        #expect(preferences.leading == .remind)
        #expect(preferences.leading.action == .remind)
        #expect(preferences.trailing == .trash)
    }

    @Test func goingToALocationClosesTheMailboxList() async throws {
        let phone = await loadedPhone()
        phone.present(.mailboxes)
        let location = try #require(phone.tabs.first?.location)
        phone.go(to: location)
        #expect(phone.sheet == nil)
    }

    @Test func calendarAndReviewAreFullScreenAndTheRestAreSheets() {
        for kind in PhoneSheet.Kind.allCases {
            let expected: PhoneSheet.Style = [.calendar, .reviewQueue, .welcomeTour].contains(kind) ? .fullScreen : .sheet
            #expect(kind.style == expected, "\(kind)")
            #expect(!kind.detents.isEmpty)
        }
    }

    @Test func remindMeOpensFullHeightAndSendLaterCanStayHalf() {
        let remind = PhoneSheet.timePicker(PhoneTimePickRequest(purpose: .remind, threads: []))
        #expect(remind.detents == [.large])
        let later = PhoneSheet.timePicker(PhoneTimePickRequest(purpose: .sendLater, threads: []))
        #expect(later.detents == [.medium, .large])
    }

    @Test func identityIsTheDestinationNotItsPayload() {
        #expect(PhoneSheet.settings(nil).id == PhoneSheet.settings(.general).id)
        #expect(PhoneSheet.dayContext(Date(timeIntervalSince1970: 0)).id == PhoneSheet.dayContext(Date()).id)
        let ids = PhoneSheet.Kind.allCases.map(\.rawValue)
        #expect(Set(ids).count == ids.count)
    }

    @Test func everySettingsPageIsListedOnceAndNothingIsAI() {
        let listed = SettingsPage.Grouping.allCases.flatMap(\.pages)
        #expect(Set(listed) == Set(SettingsPage.allCases))
        #expect(listed.count == SettingsPage.allCases.count)
        let expected: Set<String> = ["Accounts", "General", "Appearance", "Notifications", "Inbox and splits",
                                     "Importance", "Blocked senders", "VIPs", "Cleanup", "Labels", "Mailboxes",
                                     "Search", "Snippets", "Calendar", "Privacy", "iCloud", "Advanced"]
        #expect(Set(listed.map(\.title)) == expected)
    }

    @Test func servicesResolveByType() {
        final class Marker {}
        let services = PhoneServices()
        #expect(services.resolve(Marker.self) == nil)
        let marker = Marker()
        services.register(marker)
        #expect(services.resolve(Marker.self) === marker)
        services.remove(Marker.self)
        #expect(services.resolve(Marker.self) == nil)
    }

    @Test func eachPhoneGetsItsOwnServicesWhenGiven() async {
        let services = PhoneServices()
        let phone = PhoneMail(environment: .fake(corpus: .small), services: services)
        #expect(phone.services === services)
    }
}
