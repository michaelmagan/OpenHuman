import MailFeatures
import OpenHumanCloudSyncApple

/// The status object as the shared iCloud settings page reads it
extension ICloudStatus: ICloudSyncSource {
    public var report: ICloudSyncReport {
        ICloudSyncReport(phase: Self.phase(for: state), lastSync: lastSync, errorMessage: errorMessage,
                         parkedRecords: parkedRecords)
    }

    // Why: a build without the iCloud entitlement can never sync; the page says so instead of naming a reason to fix
    nonisolated static func phase(for state: ICloudSyncState) -> ICloudSyncReport.Phase {
        switch state {
        case .unavailable(let reason):
            reason == CloudUnavailableReason.missingEntitlement.text ? .notInBuild : .unavailable(reason)
        case .off: .off
        case .starting: .starting
        case .idle: .idle
        case .syncing: .syncing
        case .needsAttention(let message): .needsAttention(message)
        case .failed(let message): .failed(message)
        }
    }
}
