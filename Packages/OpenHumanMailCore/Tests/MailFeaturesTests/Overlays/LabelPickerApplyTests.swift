import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

@MainActor
@Suite(.timeLimit(.minutes(2))) struct LabelPickerApplyTests {
    private func fixture() async throws -> (OverlayFixture, ThreadKey, LabelInfo) {
        let f = OverlayFixture(corpus: .rich(threadCount: 60, now: fixedNow))
        await f.loaded()
        let state = try #require(f.router.active)
        await untilObserved { state.labels.contains { $0.displayName == "Clients" } }
        let key = try #require(f.router.list?.cursor)
        let clients = try #require(state.labels.first { $0.displayName == "Clients" })
        return (f, key, clients)
    }

    @Test func applyChangesAppliesTheToggledLabels() async throws {
        let (f, key, clients) = try await fixture()
        let before = f.store.labelNames(of: key)
        await f.run(.label)
        let picker = try #require(f.labelPicker)
        picker.query = "clients"
        let row = try #require(picker.rows.first { $0.title == "Clients" })
        picker.moveCursor(by: picker.rows.firstIndex(of: row)!)
        picker.toggleCursor()
        // A search that no longer lists the toggled row must not change what is applied
        picker.query = "zzzz-no-such-label"
        #expect(picker.changes.add.map(\.id) == [clients.id])
        picker.applyChanges()
        #expect(picker.isClosed)
        await f.settled()
        #expect(f.store.labelNames(of: key) == before.union(["Clients"]))
    }

    @Test func applyChangesJustClosesWhenNothingWasToggled() async throws {
        let (f, key, _) = try await fixture()
        let before = f.store.labelNames(of: key)
        await f.run(.label)
        let picker = try #require(f.labelPicker)
        picker.applyChanges()
        #expect(picker.isClosed)
        await f.settled()
        #expect(f.store.labelNames(of: key) == before)
    }
}
