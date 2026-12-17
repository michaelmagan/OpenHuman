import Foundation
import MailFeatures
import OpenHumanCloudSync
import OpenHumanCloudSyncAdapters
import OpenHumanCloudSyncTesting
import OpenHumanCore
import OpenHumanStore
import Testing

/// Orders of events around seeds, starting, stopping, iCloud accounts and unreadable records that must never delete,
/// overwrite, duplicate or strand what a person set up
@Suite("Sync edge cases never lose configuration")
struct SyncEdgeCaseTests {
    private let undoRecord = CloudRecordID(zone: .app, name: "global/undo_send_seconds")

    // MARK: Seeds

    @Test func defaultSplitsDeletedHereNeverComeBackAndTheImportanceRoleStays() async throws {
        let world = World()
        let phone = try await world.node("Phone")
        let mac = try await world.node("Mac", start: false)
        let account = try mac.account
        let vip = try mac.store.upsertSplit(account: account, id: nil, name: "VIP", ruleText: "from:boss@example.test",
                                            position: nil, enabled: true)
        try mac.store.setImportanceSplit(account: account, vip)
        for name in ["Important", "Calendar"] {
            let split = try #require(mac.store.splits(account: account).first { $0.name == name })
            try mac.store.deleteSplit(split.id)
        }
        // On the phone both default splits are edited, so they reach the cloud
        world.later()
        for (name, renamed) in [("Important", "Top"), ("Calendar", "Meetings")] {
            let split = try #require(phone.store.splits(account: phone.account).first { $0.name == name })
            _ = try phone.store.upsertSplit(account: phone.account, id: split.id, name: renamed, ruleText: split.ruleText,
                                            position: split.position, enabled: true)
        }
        await phone.sync()
        world.keychain.deliver()

        await mac.service.start()
        await world.settle(mac, phone)
        #expect(try splitNames(mac) == ["VIP"], "a default split deleted here is not created from another device's copy")
        #expect(try mac.store.splits(account: account).first { $0.isImportanceSplit }?.name == "VIP")
        #expect(try splitNames(phone).contains("Meetings"), "the phone keeps its edited split")
        #expect(world.records(.account(email: "me@example.test"), prefix: "split.").allSatisfy { !$0.deleted })
    }

    @Test func aSeedEntryRemovedOnOneDeviceIsNotBroughtBackByANewDevice() async throws {
        let world = World()
        let a = try await world.node("A")
        let team = try a.store.upsertSplit(account: a.account, id: nil, name: "Team", ruleText: "from:team.example.test",
                                           position: nil, enabled: true)
        // Calendar no longer hides when empty; Team does
        try a.store.setSetting(.hideSplitWhenEmpty, [team.rawValue], scope: .account(a.account))
        await a.sync()
        world.keychain.deliver()

        let b = try await world.node("B")
        await world.settle(a, b)
        let onB = try #require(b.store.splits(account: b.account).first { $0.name == "Team" })
        #expect(try a.store.setting(.hideSplitWhenEmpty, scope: .account(a.account)) == [team.rawValue])
        #expect(try b.store.setting(.hideSplitWhenEmpty, scope: .account(b.account)) == [onB.id.rawValue])
    }

    // MARK: Lists

    @Test func aListEntryWhoseSplitArrivesInTheSameFetchLands() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        world.later()
        let team = try a.store.upsertSplit(account: a.account, id: nil, name: "Team", ruleText: "from:team.example.test",
                                           position: nil, enabled: true)
        let calendar = try #require(a.store.splits(account: a.account).first { $0.name == "Calendar" })
        try a.store.setSetting(.hideSplitWhenEmpty, [calendar.id.rawValue, team.rawValue], scope: .account(a.account))
        await world.settle(a, b)

        let teamOnB = try #require(b.store.splits(account: b.account).first { $0.name == "Team" })
        let calendarOnB = try #require(b.store.splits(account: b.account).first { $0.name == "Calendar" })
        #expect(Set(try b.store.setting(.hideSplitWhenEmpty, scope: .account(b.account)))
                == [calendarOnB.id.rawValue, teamOnB.id.rawValue])
    }

    // MARK: Off, starting, deleting

    @Test func turningOffWhileTheEngineStartsLeavesItStopped() async throws {
        let world = World()
        let a = try await world.node("A", start: false)
        let gate = a.control.holdNextAccountCheck()
        let starting = Task { await a.service.start() }
        await gate.reached()
        await a.service.turnOffKeepLocal()
        gate.open()
        await starting.value
        #expect(await a.engine.status != .running, "the start that was overtaken does not leave the engine running")
        #expect(await a.service.current.state == .off)
    }

    @Test func aRecordHandedOverWhileOffWaitsAndLandsWhenSyncIsTurnedOn() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        try a.store.setSetting(.undoSendSeconds, 20, scope: .global)
        await world.settle(a, b)
        await a.service.turnOffKeepLocal()
        world.later()
        try b.store.setSetting(.undoSendSeconds, 45, scope: .global)
        await b.sync()

        // The engine runs anyway, as an automatic CloudKit fetch would, and hands the record over
        _ = await a.engine.start()
        _ = await a.engine.fetch()
        #expect(try a.store.setting(.undoSendSeconds, scope: .global) == 20, "nothing is applied while sync is off")
        await #expect(throws: CloudReconcilerError.self) {
            try await a.reconciler.apply(CloudLocalChange(id: undoRecord, type: SettingsAdapter.type.name, values: ["v": 1],
                                                          isDeleted: false))
        }
        await a.engine.stop()

        await a.service.turnOn()
        #expect(try a.store.setting(.undoSendSeconds, scope: .global) == 45, "the record that waited is applied")
    }

    @Test func deletingTheICloudCopyDuringAPassLeavesNoLedgerOrQueuedUpload() async throws {
        let world = World()
        let a = try await world.node("A")
        await a.sync()
        try a.store.setSetting(.undoSendSeconds, 33, scope: .global)
        let gate = a.settingsSnapshotGate.arm()
        let scan = Task { await a.service.scanNow() }
        await gate.reached()
        let deletion = Task { try await a.service.deleteICloudCopy() }
        for _ in 0..<100 { await Task.yield() }
        gate.open()
        await scan.value
        try await deletion.value

        #expect(a.ledger.isEmpty)
        #expect(await a.engine.pendingUploadCount() == 0)
        #expect(await a.engine.recordIDs().isEmpty)
        #expect(await a.service.current.state == .off)
    }

    @Test func aQueuedUploadWaitsForTheFirstCompleteFetch() async throws {
        let world = World()
        let a = try await world.node("A", start: false)
        _ = await a.engine.start()
        try await a.engine.recordLocalChange(undoRecord, type: SettingsAdapter.type.name, values: ["v": 5])
        a.control.setFailFetches(true)
        await a.service.start()
        await a.sync()
        #expect(world.cloud.records(in: .app).isEmpty, "nothing queued goes up before a fetch has completed")

        a.control.setFailFetches(false)
        await a.sync()
        #expect(world.cloud.record(undoRecord) != nil)
    }

    // MARK: Unreadable records

    @Test func aRecordThatCouldNotBeReadIsNeverOverwrittenFromHere() async throws {
        let world = World()
        let a = try await world.node("A")
        try a.store.setSetting(.undoSendSeconds, 50, scope: .global)
        await a.sync()
        world.keychain.deliver()

        let b = try await world.node("B", start: false)
        try b.store.setSetting(.undoSendSeconds, 5, scope: .global)
        b.control.setUnreadable([undoRecord.name])
        world.later()
        await b.service.start()
        await world.settle(a, b)
        #expect(world.cloud.record(undoRecord)?.device == a.engine.deviceID, "B sent nothing over a record it could not read")
        #expect(try a.store.setting(.undoSendSeconds, scope: .global) == 50)

        // A readable copy arrives later: the cloud's value wins as at any first contact
        b.control.setUnreadable([])
        world.later()
        try a.store.setSetting(.undoSendSeconds, 51, scope: .global)
        await world.settle(a, b)
        #expect(try b.store.setting(.undoSendSeconds, scope: .global) == 51)
    }

    // MARK: iCloud accounts

    @Test func comingBackToAnICloudAccountAdoptsItsValuesAndSendsNothingFromTheOtherAccount() async throws {
        let world = World()
        let a = try await world.node("A")
        let d = try await world.node("D")
        for (name, rule) in [("Team", "from:team.example.test"), ("Work", "from:work.example.test")] {
            _ = try a.store.upsertSplit(account: a.account, id: nil, name: name, ruleText: rule, position: nil, enabled: true)
        }
        await world.settle(a, d)
        #expect(try splitNames(d).contains("Team"))

        d.identity.withLock { $0 = "icloud-user-2" }
        await d.device.switchAccount(to: FakeCloudAccount())
        await d.sync()
        await d.service.turnOn()
        await d.sync()

        // While signed in to the other account, D deletes one split and renames another
        world.later()
        let team = try #require(d.store.splits(account: d.account).first { $0.name == "Team" })
        try d.store.deleteSplit(team.id)
        let work = try #require(d.store.splits(account: d.account).first { $0.name == "Work" })
        _ = try d.store.upsertSplit(account: d.account, id: work.id, name: "Work mail", ruleText: work.ruleText,
                                    position: work.position, enabled: true)
        await d.sync()

        d.identity.withLock { $0 = "icloud-user-1" }
        await d.device.switchAccount(to: world.cloud)
        await d.sync()
        await d.service.turnOn()
        await d.sync()
        await world.settle(a, d)

        let names = try splitNames(a)
        #expect(names.contains("Team") && names.contains("Work") && !names.contains("Work mail"),
                "values set while D was on another account never reach this one")
        #expect(try splitNames(d) == names, "D meets the account again as a new device: the cloud's values win")
    }

    // MARK: Rules

    @Test func editingARuleKeptUnderTwoIdsNeitherDuplicatesNorDeletesIt() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        func keywords(_ node: Node) throws -> [String] {
            try node.store.importanceRules(account: nil).filter { $0.definition.kind == .keyword }.map(\.definition.value).sorted()
        }

        // A's rule keeps the id of its first content after an edit; B made the same rule from scratch and sent it first
        let made = try #require(try a.store.addImportanceRule(.init(accountID: a.account, kind: .keyword, value: "invoice",
                                                                     effect: .important)).ruleIDs.first)
        await a.sync()
        world.keychain.deliver()
        world.later()
        _ = try b.store.addImportanceRule(.init(accountID: b.account, kind: .keyword, value: "receipt", effect: .important))
        await b.sync()
        world.later()
        _ = try a.store.updateImportanceRule(made, to: .init(accountID: a.account, kind: .keyword, value: "receipt",
                                                             effect: .important))
        await world.settle(a, b)
        #expect(try keywords(a) == ["receipt"], "the edit that met an equal rule kept one rule")
        #expect(try keywords(b) == ["receipt"])

        world.later()
        let onB = try #require(b.store.importanceRules(account: nil).first { $0.definition.value == "receipt" })
        _ = try b.store.updateImportanceRule(onB.id, to: .init(accountID: b.account, kind: .keyword, value: "bill",
                                                               effect: .important))
        await world.settle(a, b)
        await world.settle(a, b)
        #expect(try keywords(a) == ["bill"], "the edit replaced the twin instead of adding a second rule")
        #expect(try keywords(b) == ["bill"])
    }
}
