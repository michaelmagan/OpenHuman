import Foundation
import MailFeatures
import OpenHumanCloudSync
import OpenHumanCloudSyncAdapters
import OpenHumanCloudSyncTesting
import OpenHumanCore
import OpenHumanStore
import Testing

/// Situations that used to leave sync stuck or lose a value: a reset racing an apply, removed default splits, records
/// that could not be read, and values sent again after the iCloud copy was deleted
@Suite("Sync recovers instead of sticking")
struct SyncRecoveryTests {
    private let undoRecord = CloudRecordID(zone: .app, name: "global/undo_send_seconds")
    private let autoListsRecord = CloudRecordID(zone: .app, name: "global/compose.auto_lists")

    // MARK: Resets

    @Test(.timeLimit(.minutes(1)))
    func resettingForAnotherICloudAccountWhileARecordIsBeingAppliedFinishes() async throws {
        let world = World()
        let mac = try await world.node("Mac")

        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try openStore(at: directory)
        _ = try store.addAccount(email: "me@example.test", displayName: nil, scopes: [])
        let ledger = AdapterLedger()
        let reconciler = CloudReconciler(adapters: [SettingsAdapter(store: store)], ledger: ledger,
                                         accountInstances: { try? store.accountInstances() })
        let applies = GateSlot()
        let control = DatabaseControl()
        let device = FakeCloudDevice(account: world.cloud)
        let engine = try CloudSync(store: .inMemory,
                                   configuration: CloudSync.Configuration(deviceID: "device-phone", types: reconciler.recordTypes),
                                   keys: world.keychain.store(for: "Phone"), local: GatedLocal(reconciler, slot: applies),
                                   clock: world.clock, makeKey: { testKey("key-phone") },
                                   database: control.wrap(device.makeDatabase))
        reconciler.attach(engine)
        let identities = GateSlot()
        let user = Locked("icloud-user-1")
        let service = CloudSyncService(engine: engine, reconciler: reconciler, ledger: ledger, clock: world.clock,
                                       timing: .init(debounce: .seconds(1), foregroundInterval: nil),
                                       offMarker: directory.appendingPathComponent("cloud-sync.off"),
                                       accountIdentity: {
                                           if let gate = identities.take() { await gate.arrive() }
                                           return user.withLock { $0 }
                                       })
        await service.start()

        try mac.store.setSetting(.undoSendSeconds, 40, scope: .global)
        await mac.sync()
        world.keychain.deliver()

        // The phone is now signed in to another iCloud account. While the service asks which one, a fetch CloudKit
        // started by itself hands over the Mac's record; its apply is in flight when the engine is reset.
        user.withLock { $0 = "icloud-user-2" }
        let identity = identities.arm()
        let apply = applies.arm()
        control.makeCancelWaitForDeliveries(onCancel: { apply.open() })
        let turningOn = Task { await service.turnOn() }
        await identity.reached()
        let fetching = Task { await engine.fetch() }
        await apply.reached()
        identity.open()

        await turningOn.value
        _ = await fetching.value
        #expect(ledger.account == "icloud-user-2", "the reset finished although an apply was in flight")
    }

    // MARK: Removed default splits

    @Test func aDefaultSplitDeletedBeforeSyncIsDeletedOnThePhoneAndTheMacsOwnSplitTakesItsName() async throws {
        let world = World()
        let phone = try await world.node("Phone")
        let mac = try await world.node("Mac", start: false)
        let account = try mac.account
        let important = try #require(mac.store.splits(account: account).first { $0.name == "Important" })
        try mac.store.deleteSplit(important.id)
        let own = try mac.store.upsertSplit(account: account, id: nil, name: "Important", ruleText: "from:boss@example.test",
                                            position: nil, enabled: true)
        let rule = try #require(mac.store.splits(account: account).first { $0.id == own }).ruleText

        await mac.service.start()
        await world.settle(mac, phone)
        await world.settle(mac, phone)
        for node in [mac, phone] {
            let named = try node.store.splits(account: node.account).filter { $0.name.hasPrefix("Important") }
            #expect(named.map(\.name) == ["Important"], "\(node.name) has exactly one Important")
            #expect(named.first?.ruleText == rule, "\(node.name) keeps the Mac's split")
        }
        #expect(try splitNames(phone).contains("Calendar"), "a default split nobody removed stays")
    }

    @Test func aSplitRecreatedUnderTheNameOfARemovedDefaultGetsItsNameBackOnThePhone() async throws {
        let world = World()
        let mac = try await world.node("Mac")
        let phone = try await world.node("Phone")
        await world.settle(mac, phone)

        // The Mac deletes the default Important and makes its own under the same name and rule
        let account = try mac.account
        let important = try #require(mac.store.splits(account: account).first { $0.name == "Important" })
        try mac.store.deleteSplit(important.id)
        _ = try mac.store.upsertSplit(account: account, id: nil, name: "Important", ruleText: important.ruleText,
                                      position: nil, enabled: true)
        // The phone reads the Mac's split before the removal: it is kept as "Important (2)" for now
        let removal = "removed-default-splits/me@example.test"
        phone.control.setUnreadable([removal])
        world.later()
        await world.settle(mac, phone)
        #expect(try splitNames(phone).contains("Important (2)"))

        phone.control.setUnreadable([])
        await world.settle(mac, phone)
        #expect(try splitNames(phone) == ["Calendar", "Important"])
        #expect(try splitNames(mac) == ["Calendar", "Important"])
        let custom = try #require(world.records(.account(email: "me@example.test"), prefix: "split.").first { !$0.deleted })
        #expect(custom.device == mac.engine.deviceID, "the name given back is not sent again")
    }

    @Test func aDefaultSplitEditedOnThePhoneStaysWhenTheMacRemovedIt() async throws {
        let world = World()
        let phone = try await world.node("Phone")
        let mac = try await world.node("Mac", start: false)
        let calendar = try #require(mac.store.splits(account: mac.account).first { $0.name == "Calendar" })
        try mac.store.deleteSplit(calendar.id)
        let onPhone = try #require(phone.store.splits(account: phone.account).first { $0.name == "Calendar" })
        _ = try phone.store.upsertSplit(account: phone.account, id: onPhone.id, name: "Calendar", ruleText: onPhone.ruleText,
                                        position: onPhone.position, enabled: false)

        await mac.service.start()
        await world.settle(mac, phone)
        #expect(try splitNames(phone).contains("Calendar"), "a default split changed here is kept")
    }

    // MARK: Unreadable records

    @Test func aRecordThatWasUnreadableIsFetchedAgainByIdAndApplied() async throws {
        let world = World()
        let a = try await world.node("A")
        try a.store.setSetting(.undoSendSeconds, 50, scope: .global)
        await a.sync()

        let b = try await world.node("B", start: false)
        // Delivered once B's keychain exists, so only the unreadable record keeps B from reading A's value
        world.keychain.deliver()
        b.control.setUnreadable([undoRecord.name])
        await b.service.start()
        #expect(await b.engine.unreadableRecordIDs() == [undoRecord])
        #expect(await b.service.current.parkedRecords == 1, "the status shows the record that waits")

        // Nothing changes on the server; the record is asked for again by its id
        b.control.setUnreadable([])
        await b.sync()
        #expect(try b.store.setting(.undoSendSeconds, scope: .global) == 50)
        #expect(await b.engine.unreadableRecordIDs().isEmpty)
        #expect(await b.service.current.parkedRecords == 0)
    }

    @Test func aRecordThatStaysUnreadableStopsHoldingBackLocalEditsAfterSomePasses() async throws {
        let world = World()
        let a = try await world.node("A")
        try a.store.setSetting(.undoSendSeconds, 50, scope: .global)
        await a.sync()

        let b = try await world.node("B", start: false)
        // Delivered once B's keychain exists: once let go, B can read the server's copy when its own send conflicts
        world.keychain.deliver()
        try b.store.setSetting(.undoSendSeconds, 5, scope: .global)
        b.control.setUnreadable([undoRecord.name])
        await b.service.start()
        for _ in 1..<CloudSync.releaseAfterAttempts { await b.sync() }
        #expect(await b.engine.unreadableRecordIDs().contains(undoRecord), "still held before the last pass")
        #expect(world.cloud.record(undoRecord)?.device == a.engine.deviceID)

        await b.sync()
        #expect(await !b.engine.unreadableRecordIDs().contains(undoRecord), "let go after the last pass")
        #expect(world.cloud.record(undoRecord) != nil, "nothing was deleted")
    }

    // MARK: Deleting the iCloud copy

    @Test func valuesSentAgainAfterTheICloudCopyWasDeletedNeverBeatANewerEdit() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        try a.settings.write(.bool(false), forKey: "compose.auto_lists")
        await world.settle(a, b)
        #expect(try b.settings.value(forKey: "compose.auto_lists") == .bool(false))

        try await a.service.deleteICloudCopy()
        // B changes the setting before it learns of the deletion
        world.later()
        try b.settings.write(.bool(true), forKey: "compose.auto_lists")
        await b.service.scanNow()

        // A turns sync on again first and sends what it holds, which is older than B's edit
        world.later()
        await a.service.turnOn()
        await a.sync()
        #expect(world.cloud.record(autoListsRecord).map { $0.hlc.millis } == 1, "sent again at the earliest clock")

        world.later()
        await b.sync()
        await b.service.turnOn()
        await world.settle(a, b)
        #expect(try b.settings.value(forKey: "compose.auto_lists") == .bool(true), "the newer edit stays")
        #expect(try a.settings.value(forKey: "compose.auto_lists") == .bool(true))
    }
}
