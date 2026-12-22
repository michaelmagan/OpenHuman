#if os(macOS)
import Foundation
import MailFakes
import MailFeatures
import MailModel
import Testing
@testable import MailUI

/// Select all checks the loaded rows; the window must say how many of the place that is, and offer the rest.
@MainActor
@Suite struct SelectAllDisclosureTests {
    private static let now = Date(timeIntervalSince1970: 1_791_000_000)

    @Test func theCountIsTheRealOneAndTheRestOfThePlaceIsOffered() async throws {
        let environment = AppEnvironment.fake(corpus: .rich(threadCount: 600, now: Self.now))
        let router = environment.router
        router.start()
        defer { router.stop() }
        await awaitObserved("the inbox loads") { router.list?.state == .loaded }
        router.go(to: .system(.allMail))
        await awaitObserved("All mail loads") {
            router.list?.location == .system(.allMail) && router.list?.state == .loaded && router.list?.rows.isEmpty == false
        }
        let list = try #require(router.list)
        let state = try #require(router.active)
        try #require(list.hasUnloadedConversations)
        let total = list.conversationTotal
        let all = total.formatted()
        #expect(SelectAllCheckbox.checkedPhrase(list) == nil)
        #expect(CheckEverythingOffer.shows(router: router) == nil)

        list.toggleCheck(list.rows[0].id)
        #expect(SelectAllCheckbox.checkedPhrase(list) == "1 of \(all) checked")
        #expect(CheckEverythingOffer.shows(router: router) == nil, "offered only once every loaded row is checked")

        list.checkAll()
        #expect(list.headerCheck == .all)
        #expect(SelectAllCheckbox.checkedPhrase(list) == "100 of \(all) checked", "not \"all\" while some have not loaded")
        #expect(ShellTitles.placeParts(router) == [ShellTitles.accountName(state.account), "100 of \(all) checked"])
        let offer = try #require(CheckEverythingOffer.shows(router: router))
        #expect(offer.count == total && CheckEverythingOffer.title(offer.count) == "Select all \(all)")

        list.checkEverything()
        await awaitObserved("every conversation is checked") { list.checkedCount == total && !list.checkingEverything }
        #expect(SelectAllCheckbox.checkedPhrase(list) == "\(all) checked")
        #expect(ShellTitles.placeParts(router) == [ShellTitles.accountName(state.account), "\(all) checked"])
        #expect(CheckEverythingOffer.shows(router: router) == nil)
        #expect(list.actionTargets.count == total)

        list.clearChecks()
        #expect(ShellTitles.placeParts(router) == ShellTitles.listParts(account: ShellTitles.accountName(state.account),
                                                                        location: list.location, total: list.totalCount))
    }
}
#endif
