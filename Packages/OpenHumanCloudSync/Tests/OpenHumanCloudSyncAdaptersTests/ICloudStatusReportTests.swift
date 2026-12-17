import Foundation
import MailFeatures
import OpenHumanCloudSync
import OpenHumanCloudSyncApple
import OpenHumanCloudSyncTesting
import OpenHumanStore
import Testing
@testable import OpenHumanCloudSyncAdapters

@Suite("Status as the settings page reads it")
@MainActor
struct ICloudStatusReportTests {
    @Test func eachSyncStateMapsToThePagePhase() {
        let missing = CloudUnavailableReason.missingEntitlement.text
        let cases: [(ICloudSyncState, ICloudSyncReport.Phase)] = [
            (.unavailable(missing), .notInBuild),
            (.unavailable("Sign in to iCloud in Settings."), .unavailable("Sign in to iCloud in Settings.")),
            (.off, .off), (.starting, .starting), (.idle, .idle), (.syncing, .syncing),
            (.needsAttention("Signed out of iCloud."), .needsAttention("Signed out of iCloud.")),
            (.failed("Sync didn't finish."), .failed("Sync didn't finish.")),
        ]
        for (state, phase) in cases {
            #expect(ICloudStatus.phase(for: state) == phase, "\(state)")
        }
    }

    @Test func theReportCarriesTheLastSyncErrorAndParkedCount() {
        let status = ICloudStatus(state: .starting)
        let date = Date(timeIntervalSince1970: 1_000_000)
        status.update(CloudSyncSnapshot(state: .failed("Sync didn't finish."), lastSync: date, errorMessage: "Sync didn't finish.",
                                        parkedRecords: 3, sequence: 1))
        #expect(status.report == ICloudSyncReport(phase: .failed("Sync didn't finish."), lastSync: date,
                                                  errorMessage: "Sync didn't finish.", parkedRecords: 3))
    }

    @Test func aBuildWithoutTheEntitlementReadsAsNotInThisBuild() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try openStore(at: directory)
        let setup = CloudSyncSetup(store: store, directory: directory,
                                   gate: CloudAvailabilityGate(entitlements: { CloudEntitlements() }, accountState: { _ in .available }),
                                   makeDatabase: { _, _ in FakeCloudDevice(account: FakeCloudAccount()).makeDatabase })
        let handle = CloudSyncBootstrap.start(setup)
        await handle.started()
        let model = ICloudSettingsModel(source: handle.status)
        #expect(model.phase == .notInBuild)
        #expect(model.status.text == ICloudSettingsModel.notInBuildText)
        #expect(!model.canToggle && !model.canSyncNow && !model.canDelete)
    }
}
