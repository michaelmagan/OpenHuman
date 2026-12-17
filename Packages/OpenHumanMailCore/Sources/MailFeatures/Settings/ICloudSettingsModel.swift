import Foundation
import Observation

/// What iCloud sync reports to its settings page
public struct ICloudSyncReport: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// This build is not signed for iCloud, so sync can never run (contributor and test builds)
        case notInBuild
        /// iCloud can't be used on this device right now; the text says why
        case unavailable(String)
        /// Turned off here; local data is kept
        case off
        case starting
        case syncing
        case idle
        /// Paused until the person chooses to go on: signed out, another account, or the copy was deleted elsewhere
        case needsAttention(String)
        case failed(String)
    }

    public var phase: Phase
    public var lastSync: Date?
    public var errorMessage: String?
    /// Records fetched from iCloud that can't be applied here yet
    public var parkedRecords: Int

    public init(phase: Phase, lastSync: Date? = nil, errorMessage: String? = nil, parkedRecords: Int = 0) {
        self.phase = phase
        self.lastSync = lastSync
        self.errorMessage = errorMessage
        self.parkedRecords = parkedRecords
    }
}

/// The sync service as the iCloud settings page sees it. Reading `report` from an observable source lets a view follow
/// its changes.
@MainActor
public protocol ICloudSyncSource: AnyObject {
    var report: ICloudSyncReport { get }
    func syncNow() async
    /// Stops syncing and keeps every local item
    func turnOffKeepLocal() async
    /// Starts again after turning off, or goes on after a pause that waited for a choice
    func turnOn() async
    /// Deletes this app's data from iCloud and turns sync off here; local data stays
    func deleteICloudCopy() async throws
}

public enum ICloudStatusTone: Sendable, Hashable {
    case secondary, warning, danger
}

public struct ICloudStatusLine: Sendable, Equatable {
    public var text: String
    public var detail: String?
    public var tone: ICloudStatusTone

    public init(text: String, detail: String? = nil, tone: ICloudStatusTone = .secondary) {
        self.text = text
        self.detail = detail
        self.tone = tone
    }
}

/// The Settings > iCloud page on both platforms: one status line, Sync now, the on/off switch and, under Advanced,
/// deleting the iCloud copy after a confirmation
@MainActor @Observable
public final class ICloudSettingsModel {
    public static let pageTitle = "iCloud"
    public static let notInBuildText = "iCloud isn't available in this build"
    public static let syncsHelp = "Syncs splits, importance rules, snippets and most settings with your other devices. "
        + "Your Gmail messages sync through Gmail."
    public static let toggleTitle = "Sync with iCloud"
    public static let offDetail = "Data on this device is kept."
    public static let toggleHelp = "Off stops syncing and keeps everything on this device."
    public static let syncNowTitle = "Sync now"
    public static let resumeTitle = "Resume"
    public static let resumeHelp = "Sync again with the iCloud account signed in now."
    public static let parkedTitle = "Not applied yet"
    public static let parkedHelp = "Items from iCloud that can't be applied here yet, for example ones saved by a newer "
        + "version of Mail. They apply after an update."
    public static let advancedTitle = "Advanced"
    public static let deleteTitle = "Delete iCloud copy"
    public static let deleteHelp = "Removes Mail's data from iCloud. Data on this device is kept."
    public static let deleteConfirmTitle = "Delete the iCloud copy?"
    public static let deleteConfirmMessage = "Mail's data is removed from iCloud and sync turns off here. "
        + "Everything on this device is kept."
    public static let deleteConfirmAction = "Delete"
    public static let deleteFailedText = "Couldn't delete the iCloud copy."

    @ObservationIgnored private let source: (any ICloudSyncSource)?
    @ObservationIgnored private let clock: () -> Date
    public private(set) var isWorking = false
    public var confirmingDelete = false
    public private(set) var actionError: String?

    /// `source` is nil when the app runs without a sync service (a test host, a developer home)
    public init(source: (any ICloudSyncSource)?, now: @escaping () -> Date = Date.init) {
        self.source = source
        self.clock = now
    }

    public var report: ICloudSyncReport { source?.report ?? ICloudSyncReport(phase: .notInBuild) }

    public var phase: ICloudSyncReport.Phase { report.phase }

    public var isInBuild: Bool { phase != .notInBuild }

    public var status: ICloudStatusLine { status(at: clock()) }

    public func status(at now: Date) -> ICloudStatusLine {
        let report = report
        switch report.phase {
        case .notInBuild:
            return ICloudStatusLine(text: Self.notInBuildText)
        case .unavailable(let reason):
            return ICloudStatusLine(text: "Unavailable", detail: reason, tone: .warning)
        case .off:
            guard let error = report.errorMessage else { return ICloudStatusLine(text: "Off", detail: Self.offDetail) }
            return ICloudStatusLine(text: "Off", detail: error, tone: .danger)
        case .starting:
            return ICloudStatusLine(text: "Starting…")
        case .syncing:
            return ICloudStatusLine(text: "Syncing…")
        case .idle:
            guard let last = report.lastSync else { return ICloudStatusLine(text: "Up to date") }
            return ICloudStatusLine(text: "Up to date · " + Self.relative(last, now: now))
        case .needsAttention(let message):
            return ICloudStatusLine(text: "Paused", detail: message, tone: .warning)
        case .failed(let message):
            return ICloudStatusLine(text: "Failed", detail: report.errorMessage ?? message, tone: .danger)
        }
    }

    /// The switch's position: on unless turned off here or iCloud can't be used
    public var isOn: Bool {
        switch phase {
        case .notInBuild, .unavailable, .off: false
        case .starting, .syncing, .idle, .needsAttention, .failed: true
        }
    }

    public var canToggle: Bool {
        guard !isWorking else { return false }
        switch phase {
        case .notInBuild, .unavailable: return false
        default: return true
        }
    }

    public var canSyncNow: Bool {
        guard !isWorking else { return false }
        switch phase {
        case .idle, .failed: return true
        default: return false
        }
    }

    /// A pause that waits for the person: shown as a Resume button
    public var canResume: Bool {
        guard !isWorking, case .needsAttention = phase else { return false }
        return true
    }

    public var canDelete: Bool {
        guard !isWorking else { return false }
        switch phase {
        case .notInBuild, .unavailable, .starting: return false
        default: return true
        }
    }

    /// The count beside "Not applied yet"; nil hides the row
    public var parkedCount: Int? {
        let count = report.parkedRecords
        return isInBuild && count > 0 ? count : nil
    }

    /// An error from the last action that the status line doesn't already show
    public var visibleActionError: String? {
        guard let actionError, actionError != status.detail else { return nil }
        return actionError
    }

    public func setOn(_ on: Bool) async {
        guard canToggle, on != isOn else { return }
        await run { source in
            if on { await source.turnOn() } else { await source.turnOffKeepLocal() }
        }
    }

    public func syncNow() async {
        guard canSyncNow else { return }
        await run { await $0.syncNow() }
    }

    public func resume() async {
        guard canResume else { return }
        await run { await $0.turnOn() }
    }

    public func requestDelete() {
        guard canDelete else { return }
        actionError = nil
        confirmingDelete = true
    }

    public func cancelDelete() {
        confirmingDelete = false
    }

    public func confirmDelete() async {
        guard confirmingDelete else { return }
        confirmingDelete = false
        guard canDelete, let source else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await source.deleteICloudCopy()
        } catch {
            actionError = (error as? LocalizedError)?.errorDescription ?? Self.deleteFailedText
        }
    }

    private func run(_ action: @MainActor (any ICloudSyncSource) async -> Void) async {
        guard let source else { return }
        actionError = nil
        isWorking = true
        defer { isWorking = false }
        await action(source)
    }

    nonisolated static func relative(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let days = Int(seconds / 86_400)
        if days >= 1 { return days == 1 ? "1 day ago" : "\(days) days ago" }
        return StatusModel.relative(date, now: now)
    }
}
