import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

private let utcCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

private let formatting = ThreadRowFormatting(calendar: utcCalendar, locale: Locale(identifier: "en_US"))

private func utcDay(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
    utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

private func makeKey(_ n: Int64) -> ThreadKey {
    ThreadKey(account: AccountID(1), rowID: n, gmailThreadID: GmailThreadID("t\(n)"))
}

private func makeRow(_ n: Int64, at date: Date, unread: Bool = false, starred: Bool = false,
                     labels: [Int64] = []) -> ThreadRow {
    ThreadRow(id: makeKey(n), subject: "Subject \(n)", snippet: "s", participantsDisplay: "Sender \(n)",
              participants: [], messageCount: 1, unreadCount: unread ? 1 : 0, draftCount: 0, attachmentCount: 0,
              isUnread: unread, isStarred: starred, isImportant: false, userLabelIDs: labels, lastMessageAt: date,
              sortAt: date)
}

@MainActor
private final class RowEventCounter {
    var rowEvents = 0
}

@Suite struct ThreadListUpdateEfficiencyTests {
    @Test func translateInPlaceAndNoOpEditsMatchDisplayIndices() {
        let now = utcDay(2026, 10, 20, 15)
        let rows = [
            makeRow(1, at: utcDay(2026, 10, 20, 9)),
            makeRow(2, at: utcDay(2026, 10, 19, 10)),
            makeRow(3, at: utcDay(2026, 10, 15, 10)),
            makeRow(4, at: utcDay(2026, 9, 12, 10)),
        ]
        let groups = ThreadListGroups.make(rows: rows, format: formatting, now: now)
        #expect(groups.headers.map(\.group) == [.yesterday, .lastSevenDays, .month(year: 2026, month: 9)])
        #expect(ThreadListGroups.translate(.none, from: groups, to: groups) == .none)

        let reconfigured = ThreadListChange.update(ThreadListEdit(reconfigured: IndexSet([0, 2, 3])))
        let translated = ThreadListGroups.translate(reconfigured, from: groups, to: groups)
        let expected = IndexSet([
            groups.displayIndex(ofRow: 0),
            groups.displayIndex(ofRow: 2),
            groups.displayIndex(ofRow: 3),
        ])
        #expect(translated == .update(ThreadListEdit(reconfigured: expected)))
    }

    @Test func overlayApplyHandlesNoOpSinglePatchAndHiddenCombinations() {
        let now = utcDay(2026, 10, 20, 15)
        let rows = [
            makeRow(1, at: utcDay(2026, 10, 20, 11), unread: false),
            makeRow(2, at: utcDay(2026, 10, 20, 10), unread: true),
            makeRow(3, at: utcDay(2026, 10, 20, 9), unread: false),
            makeRow(4, at: utcDay(2026, 10, 20, 8), unread: true),
        ]

        // Empty overlay returns the original rows unchanged.
        let empty = ThreadListOverlay()
        let emptyApplied = empty.apply(to: rows)
        #expect(emptyApplied.rows == rows && emptyApplied.hiddenCount == 0)

        // localReads for already-read rows and off-list keys produces an identical no-op result.
        var noOpOverlay = ThreadListOverlay()
        noOpOverlay.markReadLocally(makeKey(1), through: now)
        noOpOverlay.markReadLocally(makeKey(999), through: now)
        let noOpApplied = noOpOverlay.apply(to: rows)
        #expect(noOpApplied.rows == rows && noOpApplied.hiddenCount == 0)

        // Hidden key absent from rows + single-row patch modifies only that row.
        var patchOnly = noOpOverlay
        patchOnly.add(OptimisticEffect(hidden: [makeKey(999)], patches: [makeKey(3): RowPatch(isStarred: true)]), at: now)
        let patchApplied = patchOnly.apply(to: rows)
        #expect(patchApplied.hiddenCount == 0)
        #expect(patchApplied.rows.count == 4)
        #expect(patchApplied.rows[2].isStarred)
        #expect(!patchApplied.rows[0].isStarred && !patchApplied.rows[1].isStarred)

        // Combining localReads, hidden rows, and merged patches matches field-for-field.
        var combined = ThreadListOverlay()
        combined.markReadLocally(makeKey(2), through: now)
        combined.add(OptimisticEffect(hidden: [makeKey(1)], patches: [makeKey(2): RowPatch(isStarred: true)]), at: now)
        combined.add(OptimisticEffect(hidden: [makeKey(4)], patches: [makeKey(3): RowPatch(addUserLabels: [7])]), at: now)
        let result = combined.apply(to: rows)
        #expect(result.hiddenCount == 2)
        #expect(result.rows.map(\.id) == [makeKey(2), makeKey(3)])
        #expect(!result.rows[0].isUnread && result.rows[0].isStarred)
        #expect(result.rows[1].userLabelIDs == [7])
    }

    @MainActor
    @Test func modelSkipsRegroupOnInPlaceEditsAndRebuildsOnMembershipOrDayChange() async throws {
        let clock = FakeClock(utcDay(2026, 10, 20, 15))
        let store = FakeMailStore(corpus: .make(threadCount: 60, now: clock.now), options: .manual)
        let model = ThreadListModel(data: store, location: .system(.inbox), account: AccountID(1), now: { clock.now })
        model.groupFormatting = formatting
        model.groupsByDate = true
        model.start()
        defer { model.stop() }
        await untilObserved { model.state == .loaded && model.rows.count == 60 }

        #expect(!model.groups.isEmpty)
        let buildsAfterLoad = model.groupBuilds
        #expect(buildsAfterLoad >= 1)
        let groupsAfterLoad = model.groups

        // Local read on an unread row updates the row without recomputing date groups.
        let firstUnread = model.rows.first(where: \.isUnread)
        let unreadRow = try #require(firstUnread)
        model.markReadLocally(unreadRow.id, through: clock.now)
        #expect(model.row(for: unreadRow.id)?.isUnread == false)
        #expect(model.groupBuilds == buildsAfterLoad)
        #expect(model.groups == groupsAfterLoad)

        // Optimistic star/unstar and label patches also keep date groups without rebuilding.
        let target = model.rows[0]
        _ = model.applyOptimistic(target.isStarred ? .unstar([target.id]) : .star([target.id]))
        #expect(model.row(for: target.id)?.isStarred == !target.isStarred)
        #expect(model.groupBuilds == buildsAfterLoad)

        _ = model.applyOptimisticLabel(named: "Work", to: [target.id])
        #expect(model.groupBuilds == buildsAfterLoad)

        // Removing a row changes membership, so date groups rebuild and stay exact.
        _ = model.applyOptimistic(.markDone([target.id]))
        #expect(model.groupBuilds == buildsAfterLoad + 1)
        #expect(model.groups == ThreadListGroups.make(rows: model.rows, format: formatting, now: clock.now))

        // Crossing midnight invalidates the cached day stamp on the next update.
        let buildsBeforeMidnight = model.groupBuilds
        clock.advance(by: 24 * 60 * 60)
        let remaining = model.rows[0]
        _ = model.applyOptimistic(remaining.isStarred ? .unstar([remaining.id]) : .star([remaining.id]))
        #expect(model.groupBuilds == buildsBeforeMidnight + 1)
        #expect(model.groups == ThreadListGroups.make(rows: model.rows, format: formatting, now: clock.now))
    }

    @MainActor
    @Test func noOpLocalReadAndNoOpOptimisticPatchSkipRedundantRevisions() async throws {
        let clock = FakeClock(utcDay(2026, 10, 20, 15))
        let store = FakeMailStore(corpus: .make(threadCount: 20, now: clock.now), options: .manual)
        let model = ThreadListModel(data: store, location: .system(.inbox), account: AccountID(1), now: { clock.now })
        model.start()
        defer { model.stop() }
        await untilObserved { model.state == .loaded && model.rows.count == 20 }

        let counter = RowEventCounter()
        model.addListener(counter) { event in
            if case .rows = event { counter.rowEvents += 1 }
        }

        // Mark an unread row read once so it is guaranteed read, then test a no-op markReadLocally on an already-read row.
        let alreadyRead = try #require(model.rows.first(where: { !$0.isUnread }))
        let revBeforeRead = model.revision
        let eventsBeforeRead = counter.rowEvents
        model.markReadLocally(alreadyRead.id, through: clock.now)
        #expect(model.revision == revBeforeRead)
        #expect(counter.rowEvents == eventsBeforeRead)

        // Apply a star patch to a row that is already starred (ensure one is starred first).
        let row0 = model.rows[0]
        if !row0.isStarred {
            _ = model.applyOptimistic(.star([row0.id]))
        }
        let revBeforeNoOpStar = model.revision
        let eventsBeforeNoOpStar = counter.rowEvents
        let ticket = model.applyOptimistic(.star([row0.id]))
        #expect(ticket != nil)
        #expect(model.revision == revBeforeNoOpStar)
        #expect(counter.rowEvents == eventsBeforeNoOpStar)
    }
}
