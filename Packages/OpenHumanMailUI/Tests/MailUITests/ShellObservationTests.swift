#if os(macOS)
import Foundation
import MailFakes
import MailFeatures
import MailModel
import Observation
import SwiftUI
import Testing
@testable import MailUI

/// What the window's SwiftUI bodies observe: a change they do not draw must not re-run them.
@MainActor
@Suite(.serialized) struct ShellObservationTests {
    private static let now = Date(timeIntervalSince1970: 1_791_000_000)

    private final class Fired: @unchecked Sendable { var value = false }

    private func tracking(_ read: () -> Void) -> Fired {
        let fired = Fired()
        withObservationTracking(read) { fired.value = true }
        return fired
    }

    private func loadedRouter(threads: Int) async -> AppRouter {
        let environment = AppEnvironment.fake(corpus: .rich(threadCount: threads, now: Self.now))
        let router = environment.router
        router.start()
        await awaitObserved("the list loads") { router.list?.state == .loaded && (router.list?.rows.count ?? 0) >= 3 }
        return router
    }

    @Test func openingAConversationAndLoadingItsBodiesLeavesTheWindowBodyAlone() async throws {
        let router = await loadedRouter(threads: 20)
        defer { router.stop() }
        let shell = MailShellView(router: router) { EmptyView() }
        let window = tracking { _ = shell.body }
        let titles = tracking { _ = (ShellTitles.title(router), ShellTitles.subtitle(router)) }

        let thread = try #require(router.list?.rows.first?.id)
        router.open(thread)
        await awaitObserved("the conversation and its bodies load") {
            guard let reader = router.reader, reader.thread == thread, reader.state == .loaded else { return false }
            let expanded = reader.messages.filter(\.isExpanded)
            return !expanded.isEmpty && expanded.allSatisfy { if case .rendered = $0.body { true } else { false } }
        }
        #expect(titles.value, "the titles follow the open conversation")
        #expect(!window.value, "the titles re-evaluate on their own, not the sidebar, toolbar and mail column with them")
    }

    @Test func theMailColumnIgnoresRowChangesUntilSomethingIsChecked() async throws {
        let router = await loadedRouter(threads: 20)
        defer { router.stop() }
        let list = try #require(router.list)
        let column = ShellDetailColumn(router: router, hints: nil) { EmptyView() }

        let rows = tracking { _ = list.rows }
        let idleColumn = tracking { _ = column.body }
        let idleCheckbox = tracking { _ = SelectAllCheckbox(list: list, descriptors: []).body }
        _ = list.applyOptimistic(.markDone([list.rows[2].id]))
        #expect(rows.value, "the list changed")
        #expect(!idleColumn.value, "with nothing checked the mail column does not read the rows")
        #expect(!idleCheckbox.value, "with nothing checked the select-all box does not read the rows")

        #expect(list.toggleCheck(list.rows[0].id))
        let checkedColumn = tracking { _ = column.body }
        let checkedCheckbox = tracking { _ = SelectAllCheckbox(list: list, descriptors: []).body }
        _ = list.applyOptimistic(.markDone([list.rows[1].id]))
        #expect(checkedColumn.value, "with a check, the select-before hint follows the rows")
        #expect(checkedCheckbox.value, "with a check, the select-all box follows the rows")
    }
}
#endif
