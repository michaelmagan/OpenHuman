import Foundation
import MailFeatures
import OpenHumanCloudSync
@testable import OpenHumanCloudSyncAdapters
import OpenHumanCloudSyncTesting
import OpenHumanCore
import OpenHumanStore
import SQLite3
import Testing

/// Sequences of events that must never delete or overwrite what a person set up
@Suite("Sync never loses configuration")
struct SyncSafetyTests {
    private let vip = SettingKey<[String]>(name: "importance.vip.senders", defaultValue: [], isSafetyKey: false)

    // MARK: First contact

    @Test func aNewDeviceWhoseFetchFailedSendsNothing() async throws {
        let world = World()
        let a = try await world.node("A")
        try a.store.setSetting(.undoSendSeconds, 40, scope: .global)
        await a.sync()
        world.keychain.deliver()

        let b = try await world.node("B", start: false)
        try b.store.setSetting(.undoSendSeconds, 5, scope: .global)
        world.later()
        // The engine runs, but the first fetch fails: the cloud must not be taken for empty
        await b.engine.start()
        b.device.setAccountStatus(.temporarilyUnavailable)
        await b.service.start()
        await b.sync()
        #expect(await b.engine.pendingUploadCount() == 0)
        #expect(world.cloud.records(in: .app).allSatisfy { $0.device != b.engine.deviceID }, "B sent nothing")

        b.device.setAccountStatus(nil)
        await world.settle(a, b)
        #expect(try a.store.setting(.undoSendSeconds, scope: .global) == 40)
        #expect(try b.store.setting(.undoSendSeconds, scope: .global) == 40, "the cloud's value wins at first contact")
    }

    @Test func aMacWithRealEditsKeepsThemWhenThePhoneSeededTheCloudFirst() async throws {
        let world = World()
        let phone = try await world.node("Phone")
        try phone.store.setSetting(.undoSendSeconds, 10, scope: .global)
        await phone.sync()
        world.keychain.deliver()

        // A Mac that has been in use for a long time meets the cloud for the first time
        let mac = try await world.node("Mac", start: false)
        let important = try #require(mac.store.splits(account: mac.account).first { $0.name == "Important" })
        _ = try mac.store.upsertSplit(account: mac.account, id: important.id, name: "Priority", ruleText: important.ruleText,
                                      position: important.position, enabled: true)
        try mac.store.setSetting(.hideSplitWhenEmpty, [], scope: .account(mac.account))
        try mac.store.setSetting(.undoSendSeconds, 30, scope: .global)
        world.later()
        await mac.service.start()
        await world.settle(mac, phone)

        for node in [mac, phone] {
            #expect(try splitNames(node) == ["Calendar", "Priority"], "a seed never beats a real edit")
            #expect(try node.store.setting(.hideSplitWhenEmpty, scope: .account(node.account)) == [],
                    "removing a seeded entry is a real edit")
            #expect(try node.store.setting(.undoSendSeconds, scope: .global) == 10, "a real value in the cloud wins")
        }
    }

    @Test func aSeedSentLateNeverBeatsARealEditMadeEarlier() async throws {
        let world = World()
        // B has met the cloud already, without this account
        let b = try await world.node("B", addAccount: false)
        let a = try await world.node("A")
        let calendar = try #require(a.store.splits(account: a.account).first { $0.name == "Calendar" })
        world.later()
        _ = try a.store.upsertSplit(account: a.account, id: calendar.id, name: "Meetings", ruleText: calendar.ruleText,
                                    position: calendar.position, enabled: true)
        await a.sync()
        world.keychain.deliver()
        world.later()
        // B adds the account after A's edit and sends its seeds before it has fetched A's records
        _ = try b.store.addAccount(email: "me@example.test", displayName: nil, scopes: [])
        await b.service.scanNow()
        await world.settle(b, a)
        #expect(try splitNames(a) == ["Important", "Meetings"])
        #expect(try splitNames(b) == ["Important", "Meetings"])
    }

    // MARK: Lists

    @Test func entriesAddedOnTwoDevicesAtOnceBothStayAndARemovalReachesTheOther() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        try a.store.setSetting(vip, ["first@example.test"], scope: .account(a.account))
        await world.settle(a, b)

        world.later()
        try a.store.setSetting(vip, ["first@example.test", "from-a@example.test"], scope: .account(a.account))
        world.later()
        try b.store.setSetting(vip, ["first@example.test", "from-b@example.test"], scope: .account(b.account))
        await world.settle(a, b)
        for node in [a, b] {
            #expect(Set(try node.store.setting(vip, scope: .account(node.account)))
                    == ["first@example.test", "from-a@example.test", "from-b@example.test"])
        }

        world.later()
        try b.store.setSetting(vip, ["from-a@example.test", "from-b@example.test"], scope: .account(b.account))
        await world.settle(a, b)
        #expect(Set(try a.store.setting(vip, scope: .account(a.account))) == ["from-a@example.test", "from-b@example.test"])
    }

    @Test func blockRulesMergeByEntry() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        let key = SettingKey<SettingJSONFixture>(name: BlockSettingNames.rules, defaultValue: [], isSafetyKey: false)
        world.later()
        try a.store.setSetting(key, [["kind": "sender", "value": "spam@example.test", "created": 1]], scope: .account(a.account))
        world.later()
        try b.store.setSetting(key, [["kind": "domain", "value": "junk.example", "created": 2]], scope: .account(b.account))
        await world.settle(a, b)
        for node in [a, b] {
            let values = Set(try node.store.setting(key, scope: .account(node.account)).compactMap { $0[text: "value"] })
            #expect(values == ["spam@example.test", "junk.example"])
        }
    }

    // MARK: Splits and rules

    @Test func deletingASplitNeverDeletesItsExemptionsForOtherDevices() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        let split = try a.store.upsertSplit(account: a.account, id: nil, name: "Clients", ruleText: "from:clients.example.test",
                                            position: nil, enabled: true)
        _ = try a.store.addImportanceRule(ImportanceRuleDefinition(accountID: a.account, kind: .sender, value: "dana@example.test",
                                                                   effect: .exemptFromSplit, splitID: split))
        await world.settle(a, b)
        #expect(try b.store.importanceRules(account: nil).contains { $0.definition.effect == .exemptFromSplit })

        world.later()
        try a.store.deleteSplit(split)
        await world.settle(a, b)
        #expect(try !splitNames(b).contains("Clients"))
        let rules = world.records(.account(email: "me@example.test"), prefix: "rule.")
        #expect(!rules.isEmpty && rules.allSatisfy { !$0.deleted }, "the exemption went with its split; no delete was sent for it")
    }

    @Test func anExemptionOnADefaultSplitMadeOnBothDevicesIsOneRule() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        for node in [a, b] {
            let calendar = try #require(node.store.splits(account: node.account).first { $0.name == "Calendar" })
            _ = try node.store.addImportanceRule(ImportanceRuleDefinition(accountID: node.account, kind: .sender,
                                                                          value: "dana@example.test", effect: .exemptFromSplit,
                                                                          splitID: calendar.id))
        }
        await world.settle(a, b)
        #expect(world.records(.account(email: "me@example.test"), prefix: "rule.").count == 1)
        for node in [a, b] {
            #expect(try node.store.importanceRules(account: nil).filter { $0.definition.effect == .exemptFromSplit }.count == 1)
        }
    }

    @Test func anEqualRuleUnderAnotherIdIsDeletedWithIt() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        // A's rule keeps the id of its first content after an edit; B makes the same rule from scratch
        let made = try #require(try a.store.addImportanceRule(.init(accountID: a.account, kind: .keyword, value: "invoice",
                                                                     effect: .important)).ruleIDs.first)
        await a.sync()
        _ = try a.store.updateImportanceRule(made, to: .init(accountID: a.account, kind: .keyword, value: "receipt",
                                                             effect: .important))
        _ = try b.store.addImportanceRule(.init(accountID: b.account, kind: .keyword, value: "receipt", effect: .important))
        await world.settle(a, b)

        world.later()
        let onB = try #require(b.store.importanceRules(account: nil).first { $0.definition.value == "receipt" })
        _ = try b.store.deleteImportanceRules([onB.id])
        await world.settle(a, b)
        await world.settle(a, b)
        #expect(try a.store.importanceRules(account: nil).allSatisfy { $0.definition.value != "receipt" })
        #expect(try b.store.importanceRules(account: nil).allSatisfy { $0.definition.value != "receipt" })
    }

    // MARK: Accounts

    @Test func anAccountRemovedAndAddedAgainNeverOverwritesOrDeletesForOthers() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        let calendar = try #require(a.store.splits(account: a.account).first { $0.name == "Calendar" })
        _ = try a.store.upsertSplit(account: a.account, id: calendar.id, name: "Meetings", ruleText: calendar.ruleText,
                                    position: calendar.position, enabled: true)
        try a.store.setSetting(.remoteImages, "allow", scope: .account(a.account))
        await world.settle(a, b)
        #expect(try splitNames(b) == ["Important", "Meetings"])

        // Between two passes B removes the account and adds it again: fresh seeds, no settings
        world.later()
        try b.store.removeAccountData(b.account) { _ in }
        _ = try b.store.addAccount(email: "me@example.test", displayName: nil, scopes: [])
        await world.settle(b, a)

        #expect(try splitNames(a) == ["Important", "Meetings"])
        #expect(try a.store.setting(.remoteImages, scope: .account(a.account)) == "allow")
        #expect(try splitNames(b) == ["Important", "Meetings"], "the account added again takes what the cloud holds")
        #expect(world.records(.account(email: "me@example.test"), prefix: "").allSatisfy { !$0.deleted })
    }

    @Test func anAccountRemovedForGoodSendsNoDeletes() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        _ = try a.store.upsertSplit(account: a.account, id: nil, name: "Team", ruleText: "from:team.example.test", position: nil,
                                    enabled: true)
        await world.settle(a, b)
        try b.store.removeAccountData(b.account) { _ in }
        await world.settle(b, a)
        #expect(try splitNames(a).contains("Team"))
        #expect(world.records(.account(email: "me@example.test"), prefix: "").allSatisfy { !$0.deleted })
    }

    // MARK: Waiting records

    @Test func aListEntryNamingAMissingSplitIsLeftOutAndTheRestArrives() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        let team = try a.store.upsertSplit(account: a.account, id: nil, name: "Team", ruleText: "from:team.example.test",
                                           position: nil, enabled: true)
        await world.settle(a, b)
        world.later()
        try a.store.setSetting(.hideSplitWhenEmpty, [team.rawValue, "a-split-that-is-gone"], scope: .account(a.account))
        await world.settle(a, b)
        let onB = try #require(b.store.splits(account: b.account).first { $0.name == "Team" })
        #expect(try b.store.setting(.hideSplitWhenEmpty, scope: .account(b.account)) == [onB.id.rawValue])
    }

    @Test func aLocalDeleteOfAWaitingRuleStillReachesTheCloud() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        let split = try a.store.upsertSplit(account: a.account, id: nil, name: "Clients", ruleText: "from:clients.example.test",
                                            position: nil, enabled: true)
        let rule = try #require(try a.store.addImportanceRule(.init(accountID: a.account, kind: .sender, value: "dana@example.test",
                                                                     effect: .important)).ruleIDs.first)
        await world.settle(a, b)
        // B deletes the split while A turns the rule into an exemption from it: on B the rule now waits for a split
        world.later()
        let onBSplit = try #require(b.store.splits(account: b.account).first { $0.name == "Clients" })
        try b.store.deleteSplit(onBSplit.id)
        _ = try a.store.updateImportanceRule(rule, to: .init(accountID: a.account, kind: .sender, value: "dana@example.test",
                                                             effect: .exemptFromSplit, splitID: split))
        await a.sync()
        world.keychain.deliver()
        await b.sync()
        // The user deletes the rule on B while it waits
        world.later()
        let onB = try #require(b.store.importanceRules(account: nil).first { $0.definition.value == "dana@example.test" })
        _ = try b.store.deleteImportanceRules([onB.id])
        await b.sync()
        let records = world.records(.account(email: "me@example.test"), prefix: "rule.")
        #expect(records.contains { $0.deleted }, "the delete made while the rule waited was sent")
    }

    @Test func aSnippetWhoseFileIsMissingArrivesWithItsTextAndTheFileFollows() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        let bytes = Data("synthetic attachment".utf8)
        let file = try a.store.storeSnippetAttachment(data: bytes, filename: "notes.txt", mimeType: "text/plain")
        let url = try #require(a.store.location.snippetFileURL(file))
        try a.store.upsertSnippet(SnippetItem(id: "snip-1", name: "Intro", bodyHTML: "<p>Hi</p>", variables: [], useCount: 0,
                                              attachments: [file]))
        // The file cannot be read on A for now, so only the snippet record goes up
        let moved = url.appendingPathExtension("away")
        try FileManager.default.moveItem(at: url, to: moved)
        await world.settle(a, b)
        let early = try #require(b.store.snippets(account: nil).first { $0.name == "Intro" })
        #expect(early.bodyHTML == "<p>Hi</p>" && early.attachments.isEmpty, "the text arrives without waiting for the file")

        // An edit on B while the file is missing there keeps the file in the cloud record
        world.later()
        var edited = early
        edited.bodyHTML = "<p>Hello</p>"
        try b.store.upsertSnippet(edited)
        try FileManager.default.moveItem(at: moved, to: url)
        await world.settle(a, b)
        await world.settle(a, b)
        let late = try #require(b.store.snippets(account: nil).first { $0.name == "Intro" })
        #expect(late.bodyHTML == "<p>Hello</p>")
        #expect(late.attachments == [file], "the file follows once it is in the cloud")
        #expect(try a.store.snippets(account: nil).first { $0.name == "Intro" }?.attachments == [file])
    }

    // MARK: Turning off and deleting

    @Test func deletingTheICloudCopyWhileOffAppliesNothingHere() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        try a.store.setSetting(.undoSendSeconds, 20, scope: .global)
        await world.settle(a, b)
        await a.service.turnOffKeepLocal()
        world.later()
        try b.store.setSetting(.undoSendSeconds, 99, scope: .global)
        _ = try b.store.upsertSplit(account: b.account, id: nil, name: "From B", ruleText: "from:b.example.test", position: nil,
                                    enabled: true)
        await b.sync()
        world.keychain.deliver()

        try await a.service.deleteICloudCopy()
        #expect(try a.store.setting(.undoSendSeconds, scope: .global) == 20)
        #expect(try !splitNames(a).contains("From B"))
        #expect(await a.service.current.state == .off)
    }

    @Test func turningOffDuringAPassStaysOff() async throws {
        let world = World()
        let a = try await world.node("A")
        try a.store.setSetting(.undoSendSeconds, 25, scope: .global)
        let suspension = a.device.suspendNextUpload()
        async let pass: Void = a.service.syncNow()
        await suspension.reached()
        await a.service.turnOffKeepLocal()
        suspension.release()
        await pass
        #expect(await a.service.current.state == .off)
    }

    // MARK: Passes

    @Test func aBackgroundRefreshDuringAScanWaitsAndFetches() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        try a.store.setSetting(.undoSendSeconds, 15, scope: .global)
        world.later()
        try b.store.setSetting(.reminderDefaultTimeFixture, 9, scope: .global)
        await b.sync()
        world.keychain.deliver()

        let suspension = a.device.suspendNextUpload()
        async let scan: Void = a.service.scanNow()
        await suspension.reached()
        async let refresh: Void = a.service.backgroundRefresh()
        // The refresh is queued behind the running scan before the scan may finish
        while await !a.service.hasQueuedPass { await Task.yield() }
        suspension.release()
        await refresh
        #expect(try a.store.setting(.reminderDefaultTimeFixture, scope: .global) == 9, "the queued pass fetched")
        await scan
    }

    // MARK: iCloud account

    @Test func anICloudAccountSwitchNeverCarriesTheOldAccountsRecords() async throws {
        let world = World()
        let a = try await world.node("A")
        _ = try a.store.addAccount(email: "other@example.test", displayName: nil, scopes: [])
        let other = try #require(a.store.accounts().first { $0.email == "other@example.test" }).id
        try a.store.setSetting(.remoteImages, "allow", scope: .account(other))
        try a.store.setSetting(.remoteImages, "allow", scope: .account(a.account))
        let d = try await world.node("D")
        await world.settle(a, d)
        #expect(await d.engine.document(CloudRecordID(zone: .account(email: "other@example.test"),
                                                       name: "account/other@example.test/remote_images")) != nil,
                "D holds a record of an account it does not have")

        let second = FakeCloudAccount()
        d.identity.withLock { $0 = "icloud-user-2" }
        await d.device.switchAccount(to: second)
        await d.sync()
        await d.service.turnOn()
        await d.sync()

        #expect(second.records(in: .account(email: "other@example.test")).isEmpty, "nothing of the old account went across")
        #expect(!second.records(in: .account(email: "me@example.test")).isEmpty, "local data is met as a new device's")
        #expect(try splitNames(d) == ["Calendar", "Important"], "local data stays")
    }

    @Test func aResetThatCannotWriteTheEngineStoreKeepsSyncPausedAndSendsNothing() async throws {
        let world = World()
        let a = try await world.node("A")
        // A value to hold: with only default data the engine stores no record, and a reset deletes nothing
        try a.store.setSetting(.remoteImages, "allow", scope: .account(a.account))
        let d = try await Node("D", cloud: world.cloud, keychain: world.keychain, clock: world.clock, engineFile: true)
        await world.settle(a, d)
        #expect(await !d.engine.recordIDs().isEmpty, "the engine's store holds a record the reset must delete")
        let file = Node.engineStoreFile(in: d.directory)

        // The engine's store refuses the reset that a new iCloud account needs
        try setRecordDeletesFail(true, in: file)
        let second = FakeCloudAccount()
        d.identity.withLock { $0 = "icloud-user-2" }
        await d.device.switchAccount(to: second)
        await d.sync()
        await d.service.turnOn()
        await d.sync()

        let failed = await d.service.current
        guard case .failed = failed.state else {
            Issue.record("expected a failed state, got \(failed.state)")
            return
        }
        #expect(failed.errorMessage != nil)
        #expect(await d.engine.status != .running, "the engine never runs on the old account's state")
        #expect(second.zoneIDs.isEmpty, "nothing reached the new account")
        #expect(second.requests.allSatisfy { $0.count == 0 })

        // Once the store can be written, turning sync on resets and meets the new account as a new device
        try setRecordDeletesFail(false, in: file)
        await d.service.turnOn()
        await d.sync()
        #expect(await d.engine.status == .running)
        #expect(!second.records(in: .account(email: "me@example.test")).isEmpty)
    }
}

/// Makes every delete of a stored record in the engine's store fail (or work again), from a second connection
private func setRecordDeletesFail(_ fail: Bool, in file: URL) throws {
    struct SQLiteFailure: Error { let code: Int32 }
    var handle: OpaquePointer?
    let opened = sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE, nil)
    defer { sqlite3_close_v2(handle) }
    guard opened == SQLITE_OK else { throw SQLiteFailure(code: opened) }
    sqlite3_busy_timeout(handle, 2_000)
    let sql = fail
        ? "CREATE TRIGGER refuse_record_delete BEFORE DELETE ON records BEGIN SELECT RAISE(ABORT, 'refused'); END"
        : "DROP TRIGGER refuse_record_delete"
    let status = sqlite3_exec(handle, sql, nil, nil, nil)
    guard status == SQLITE_OK else { throw SQLiteFailure(code: status) }
}

/// A JSON setting value as the block list stores it
typealias SettingJSONFixture = [[String: SettingJSONScalar]]

enum SettingJSONScalar: Codable, Hashable, Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
    case text(String)
    case number(Double)

    init(stringLiteral value: String) { self = .text(value) }
    init(integerLiteral value: Int) { self = .number(Double(value)) }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) { self = .text(text) } else { self = .number(try container.decode(Double.self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text): try container.encode(text)
        case .number(let number): try container.encode(number)
        }
    }
}

extension Dictionary where Key == String, Value == SettingJSONScalar {
    subscript(text key: String) -> String? {
        if case .text(let value)? = self[key] { return value }
        return nil
    }
}

extension SettingKey where T == Int {
    static var reminderDefaultTimeFixture: SettingKey<Int> { .init(name: "reminders.default_time", defaultValue: 0, isSafetyKey: false) }
}
