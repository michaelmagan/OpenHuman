#if os(macOS)
import Foundation
import MailActions
import MailFakes
import MailFeatures
import MailModel
import OpenHumanCore
import Testing
@testable import MailUI

@MainActor
@Suite struct ReaderToolbarCatalogTests {
    private static let now = Date(timeIntervalSince1970: 1_791_000_000)

    private func assertEquivalent(_ cached: ReaderToolbarCatalog.Actions, _ reference: ReaderToolbarActions) {
        #expect(cached.isEmpty == reference.isEmpty)
        assertItemsMatch(cached.primary, reference.primary)
        assertItemsMatch(cached.navigation, reference.navigation)
        #expect(cached.more.count == reference.more.count)
        for (lhs, rhs) in zip(cached.more, reference.more) {
            assertItemsMatch(lhs, rhs)
        }
    }

    private func assertItemsMatch(_ lhs: [ReaderToolbarCatalog.Item], _ rhs: [ReaderToolbarActions.Item]) {
        #expect(lhs.count == rhs.count)
        for (a, b) in zip(lhs, rhs) {
            #expect(a.id == b.id)
            #expect(a.title == b.title)
            #expect(a.symbol == b.symbol)
            #expect(a.isEnabled == b.isEnabled)
            #expect(a.help == b.help)
            #expect(a.isOn == b.isOn)
            #expect(a.shortcutHint == b.shortcutHint)
        }
    }

    @Test func staticCatalogPartitionsMatchReaderToolbarActions() {
        #expect(ReaderToolbarCatalog.primaryDescriptors.map(\.id) == ReaderToolbarActions.primaryIDs)
        #expect(ReaderToolbarCatalog.navigationDescriptors == ReaderActions.navigationActions)
        #expect(ReaderToolbarCatalog.moreMenuSections == ReaderToolbarActions.moreMenuSections)
    }

    @Test func cacheReusesResolvedActionsAndInvalidatesWhenInputsChange() async throws {
        let environment = AppEnvironment.fake(corpus: .rich(threadCount: 20, now: Self.now),
                                              options: .init(remoteAck: .immediate))
        let router = environment.router
        router.start()
        defer { router.stop() }
        await awaitObserved("list loads") { router.list?.state == .loaded && (router.list?.rows.count ?? 0) >= 2 }

        let rows = try #require(router.list?.rows)
        let first = rows[0].id
        let second = rows[1].id
        router.open(first)
        await awaitObserved("first conversation loads") {
            router.reader?.thread == first && router.reader?.state == .loaded
        }
        let reader = try #require(router.reader)
        let cache = ReaderToolbarCatalog.Cache()

        let initial = cache.actions(router: router, reader: reader)
        assertEquivalent(initial, ReaderToolbarActions(router: router, reader: reader))
        #expect(cache.builds == 1)

        // Repeated lookups with unchanged state hit the cache without rebuilding sections.
        for _ in 0..<5 {
            let repeated = cache.actions(router: router, reader: reader)
            #expect(repeated == initial)
        }
        #expect(cache.builds == 1)

        // Toggling star invalidates the cache and updates the menu item title.
        let wasStarred = reader.isStarred
        #expect(router.perform(.toggleStar, source: .toolbar))
        await awaitObserved("star state updates") { router.reader?.isStarred == !wasStarred }
        let afterStar = cache.actions(router: router, reader: reader)
        #expect(cache.builds == 2)
        assertEquivalent(afterStar, ReaderToolbarActions(router: router, reader: reader))
        #expect(afterStar.item(.toggleStar)?.title == (wasStarred ? "Star" : "Unstar"))

        // Opening and closing the command palette invalidates palette-dependent items.
        environment.actions.palette.open(host: router, context: router.actionContext())
        let withPalette = cache.actions(router: router, reader: reader)
        #expect(cache.builds == 3)
        assertEquivalent(withPalette, ReaderToolbarActions(router: router, reader: reader))

        environment.actions.palette.close()
        let withoutPalette = cache.actions(router: router, reader: reader)
        #expect(cache.builds == 4)
        assertEquivalent(withoutPalette, ReaderToolbarActions(router: router, reader: reader))

        // Keymap overrides invalidate shortcut hints and help tooltips.
        environment.actions.applyKeymap(KeymapOverrides(bindings: [ActionID.markDone.rawValue: ["y"]]))
        let afterKeymap = cache.actions(router: router, reader: reader)
        #expect(cache.builds == 5)
        assertEquivalent(afterKeymap, ReaderToolbarActions(router: router, reader: reader))
        #expect(afterKeymap.item(.markDone)?.shortcutHint == "Y")

        // Opening another conversation invalidates and matches the new conversation's actions.
        router.open(second)
        await awaitObserved("second conversation loads") {
            router.reader?.thread == second && router.reader?.state == .loaded
        }
        let nextReader = try #require(router.reader)
        let forSecond = cache.actions(router: router, reader: nextReader)
        #expect(cache.builds == 6)
        assertEquivalent(forSecond, ReaderToolbarActions(router: router, reader: nextReader))

        // Explicit invalidation forces a rebuild on the next query.
        cache.invalidate()
        let rebuilt = cache.actions(router: router, reader: nextReader)
        #expect(cache.builds == 7)
        #expect(rebuilt == forSecond)
    }
}
#endif
