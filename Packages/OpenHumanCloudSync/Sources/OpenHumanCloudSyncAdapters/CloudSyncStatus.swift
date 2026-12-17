import Foundation
import Observation

/// Where iCloud sync stands, in terms a settings page can show.
public enum ICloudSyncState: Sendable, Equatable {
    /// This build or device cannot sync; the text says why ("This build isn't set up for iCloud.")
    case unavailable(String)
    /// Turned off here. Local data is kept; nothing is sent or received.
    case off
    case starting
    case idle
    case syncing
    /// A choice is needed: signed out of iCloud, another iCloud account, or the data was deleted on another device
    case needsAttention(String)
    case failed(String)
}

public struct CloudSyncSnapshot: Sendable, Equatable {
    public var state: ICloudSyncState
    public var lastSync: Date?
    public var errorMessage: String?
    public var pendingUploads: Int
    /// Records fetched but waiting here: unreadable, of a newer version, or not applied yet
    public var parkedRecords: Int
    /// Increases with every report of one service, so a report that arrives late never replaces a newer one
    public var sequence: UInt64

    public init(state: ICloudSyncState, lastSync: Date? = nil, errorMessage: String? = nil, pendingUploads: Int = 0,
                parkedRecords: Int = 0, sequence: UInt64 = 0) {
        self.state = state
        self.lastSync = lastSync
        self.errorMessage = errorMessage
        self.pendingUploads = pendingUploads
        self.parkedRecords = parkedRecords
        self.sequence = sequence
    }
}

/// Thrown by an action that needs iCloud when this build or device cannot use it
public struct CloudSyncUnavailableError: Error, Sendable, Equatable, LocalizedError {
    public let reason: String

    public init(reason: String) {
        self.reason = reason
    }

    public var errorDescription: String? { reason }
}

/// What the status object and the app lifecycle ask of the sync service. The no-op service answers all of it too.
public protocol CloudSyncControlling: Sendable {
    /// Fetch, apply, send, in that order
    func syncNow() async
    /// Stop syncing and keep every local item. Nothing in iCloud is deleted.
    func turnOffKeepLocal() async
    /// Start again after `turnOffKeepLocal`, or after a choice the engine was waiting for
    func turnOn() async
    /// Delete this app's data from iCloud, then turn sync off here. Local items stay; nothing from iCloud is applied
    /// to them on the way. Throws `CloudSyncUnavailableError` when iCloud cannot be used.
    func deleteICloudCopy() async throws
    func appDidBecomeActive() async
    func appDidEnterBackground() async
    /// One sync pass inside the time the system granted
    func backgroundRefresh() async
    /// Tell the service to look for local edits soon
    func localDataChanged() async
}

/// Observable state for a Settings page. Created by the composition root; the page only reads it and calls the actions.
@MainActor
@Observable
public final class ICloudStatus {
    public private(set) var state: ICloudSyncState
    public private(set) var lastSync: Date?
    public private(set) var errorMessage: String?
    public private(set) var pendingUploads: Int
    /// Records fetched but waiting here: unreadable, of a newer version, or not applied yet
    public private(set) var parkedRecords: Int
    @ObservationIgnored private var controller: (any CloudSyncControlling)?
    @ObservationIgnored private var sequence: UInt64 = 0

    public init(state: ICloudSyncState = .starting) {
        self.state = state
        self.lastSync = nil
        self.errorMessage = nil
        self.pendingUploads = 0
        self.parkedRecords = 0
    }

    public var isAvailable: Bool {
        if case .unavailable = state { return false }
        return true
    }

    public var isSyncing: Bool { state == .syncing || state == .starting }

    public func syncNow() async { await controller?.syncNow() }
    public func turnOffKeepLocal() async { await controller?.turnOffKeepLocal() }
    public func turnOn() async { await controller?.turnOn() }
    public func deleteICloudCopy() async throws {
        guard let controller else { throw CloudSyncUnavailableError(reason: "iCloud isn't available.") }
        try await controller.deleteICloudCopy()
    }

    func attach(_ controller: any CloudSyncControlling) { self.controller = controller }

    func update(_ snapshot: CloudSyncSnapshot) {
        if snapshot.sequence != 0 {
            guard snapshot.sequence > sequence else { return }
            sequence = snapshot.sequence
        }
        state = snapshot.state
        if let lastSync = snapshot.lastSync { self.lastSync = lastSync }
        errorMessage = snapshot.errorMessage
        pendingUploads = snapshot.pendingUploads
        parkedRecords = snapshot.parkedRecords
    }
}

/// Used when iCloud cannot be used: contributor builds without the entitlement, no iCloud account, restricted devices.
/// It never touches CloudKit and reports why.
public struct NoOpCloudSync: CloudSyncControlling {
    public let reason: String

    public init(reason: String) {
        self.reason = reason
    }

    public func syncNow() async {}
    public func turnOffKeepLocal() async {}
    public func turnOn() async {}
    public func deleteICloudCopy() async throws { throw CloudSyncUnavailableError(reason: reason) }
    public func appDidBecomeActive() async {}
    public func appDidEnterBackground() async {}
    public func backgroundRefresh() async {}
    public func localDataChanged() async {}
}
