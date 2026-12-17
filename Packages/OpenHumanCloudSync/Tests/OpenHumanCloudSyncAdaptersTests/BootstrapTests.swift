import Foundation
import OpenHumanCloudSync
import OpenHumanCloudSyncAdapters
import OpenHumanCloudSyncApple
import OpenHumanCloudSyncTesting
import OpenHumanCore
import OpenHumanStore
import Synchronization
import Testing

@Suite("Composition of the sync service")
@MainActor
struct BootstrapTests {
    @Test func aBuildWithoutTheEntitlementStartsTheNoOpServiceAndNeverBuildsADatabase() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try openStore(at: directory)
        let built = Locked(0)
        let setup = CloudSyncSetup(store: store, directory: directory,
                                   gate: CloudAvailabilityGate(entitlements: { CloudEntitlements() }, accountState: { _ in .available }),
                                   makeDatabase: { _, _ in
            built.withLock { $0 += 1 }
            return FakeCloudDevice(account: FakeCloudAccount()).makeDatabase
        })
        let handle = CloudSyncBootstrap.start(setup)
        await handle.started()

        #expect(handle.controller is NoOpCloudSync)
        #expect(handle.status.state == .unavailable(CloudUnavailableReason.missingEntitlement.text))
        #expect(!handle.status.isAvailable)
        #expect(built.withLock { $0 } == 0)
        await handle.status.syncNow()
        await #expect(throws: CloudSyncUnavailableError.self) { try await handle.status.deleteICloudCopy() }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(CloudSyncBootstrap.databaseName).path))
    }

    @Test func anAvailableContainerStartsTheServiceAndTurningOffKeepsLocalData() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try openStore(at: directory)
        _ = try store.addAccount(email: "me@example.test", displayName: nil, scopes: [])
        let cloud = FakeCloudAccount()
        let keychain = FakeSyncedKeychain()
        let device = FakeCloudDevice(account: cloud)
        let setup = CloudSyncSetup(
            store: store, directory: directory,
            gate: CloudAvailabilityGate(entitlements: { CloudEntitlements(containerIdentifiers: ["iCloud.test"]) },
                                        accountState: { _ in .available }),
            timing: .init(debounce: .seconds(1), foregroundInterval: nil),
            makeDatabase: { _, _ in device.makeDatabase },
            makeKeyStore: { _ in keychain.store(for: "A") }, keychainGroups: { [] },
            accountIdentity: { _ in "user-a" })
        let handle = CloudSyncBootstrap.start(setup)
        await handle.started()
        #expect(handle.controller is CloudSyncService)
        await Task.yield()
        let before = try store.splits(account: store.accounts()[0].id).count

        try store.setSetting(.undoSendSeconds, 30, scope: .global)
        await handle.status.syncNow()
        #expect(!cloud.records(in: .app).isEmpty, "a local setting was sent")
        #expect(cloud.records(in: .account(email: "me@example.test")).isEmpty, "untouched default splits stay on the device")

        await handle.status.turnOffKeepLocal()
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(CloudSyncBootstrap.offMarkerName).path))
        #expect(try store.splits(account: store.accounts()[0].id).count == before)
        for _ in 0..<10 { await Task.yield() }
        #expect(handle.status.state == .off)
    }

    @Test func aGateThatSaidNotNowIsAskedAgainWhenTheAppComesToTheFront() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try openStore(at: directory)
        let state = Locked(CloudAccountState.temporarilyUnavailable)
        let device = FakeCloudDevice(account: FakeCloudAccount())
        let keychain = FakeSyncedKeychain()
        let setup = CloudSyncSetup(
            store: store, directory: directory,
            gate: CloudAvailabilityGate(entitlements: { CloudEntitlements(containerIdentifiers: ["iCloud.test"]) },
                                        accountState: { _ in state.withLock { $0 } }),
            timing: .init(debounce: .seconds(1), foregroundInterval: nil),
            makeDatabase: { _, _ in device.makeDatabase },
            makeKeyStore: { _ in keychain.store(for: "A") }, keychainGroups: { [] },
            accountIdentity: { _ in "user-a" })
        let handle = CloudSyncBootstrap.start(setup)
        await handle.started()
        #expect(handle.controller is NoOpCloudSync)

        state.withLock { $0 = .available }
        await handle.appDidBecomeActive()
        #expect(handle.controller is CloudSyncService)
    }

    @Test func aMissingEntitlementIsNeverAskedAgain() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try openStore(at: directory)
        let checks = Locked(0)
        let setup = CloudSyncSetup(store: store, directory: directory,
                                   gate: CloudAvailabilityGate(entitlements: {
                                       checks.withLock { $0 += 1 }
                                       return CloudEntitlements()
                                   }, accountState: { _ in .available }),
                                   makeDatabase: { _, _ in FakeCloudDevice(account: FakeCloudAccount()).makeDatabase },
                                   accountIdentity: { _ in "user-a" })
        let handle = CloudSyncBootstrap.start(setup)
        await handle.started()
        await handle.appDidBecomeActive()
        await handle.backgroundRefresh()
        #expect(checks.withLock { $0 } == 1)
        #expect(handle.controller is NoOpCloudSync)
    }
}
