import Foundation
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

@MainActor
@Suite struct AllInboxesUpdateTests {
    private static let work = Account(id: AccountID(1), email: "me@work.example", displayName: nil, alias: "Work",
                                      health: .active)

    private func row(_ n: Int64, minutesAgo: Double, unread: Bool = false) -> ThreadRow {
        let at = fixedNow.addingTimeInterval(-minutesAgo * 60)
        return ThreadRow(id: ThreadKey(account: Self.work.id, rowID: n, gmailThreadID: GmailThreadID("t\(n)")),
                         subject: "Subject \(n)", snippet: "", participantsDisplay: "Sender \(n)", participants: [],
                         messageCount: 1, unreadCount: unread ? 1 : 0, draftCount: 0, attachmentCount: 0,
                         isUnread: unread, isStarred: false, isImportant: false, userLabelIDs: [],
                         lastMessageAt: at, sortAt: at)
    }

    @Test func identicalWindowRedeliverySkipsRebuildWhileEmptyFirstLoadClearsLoading() {
        let model = AllInboxesModel(accounts: [Self.work], open: { _ in }, done: { _ in true })
        #expect(model.isLoading && model.rebuildCount == 0)

        // First empty delivery must still rebuild so isLoading transitions to false.
        model.apply([], for: Self.work.id)
        #expect(!model.isLoading && model.rebuildCount == 1)

        // Redelivering the same empty window is a no-op.
        model.apply([], for: Self.work.id)
        #expect(model.rebuildCount == 1)

        let initial = [row(1, minutesAgo: 5), row(2, minutesAgo: 15)]
        model.apply(initial, for: Self.work.id)
        #expect(model.rebuildCount == 2)
        #expect(model.rows.map(\.id.rowID) == [1, 2])

        // Redelivering the exact same rows does not rebuild.
        model.apply(initial, for: Self.work.id)
        #expect(model.rebuildCount == 2)

        // Changing a row's unread state triggers a rebuild and updates rows.
        let updated = [row(1, minutesAgo: 5, unread: true), row(2, minutesAgo: 15)]
        model.apply(updated, for: Self.work.id)
        #expect(model.rebuildCount == 3)
        #expect(model.rows.first?.thread.isUnread == true)
    }
}
