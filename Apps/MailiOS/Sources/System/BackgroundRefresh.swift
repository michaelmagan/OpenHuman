import BackgroundTasks
import Foundation
import MailFeatures
import OpenHumanMailLive

enum BackgroundTaskKind: CaseIterable, Sendable {
    /// A short run the system grants about every quarter hour of use (about 30 seconds)
    case refresh
    /// A longer run, when the phone is idle
    case processing

    var suffix: String { self == .refresh ? "refresh" : "processing" }
    /// How long the work may run before it hands back what is left
    var budget: TimeInterval { self == .refresh ? 20 : 120 }
    /// The earliest the system may start the next run
    var interval: TimeInterval { self == .refresh ? 15 * 60 : 60 * 60 }

    func identifier(bundleID: String) -> String { "\(bundleID).\(suffix)" }
}

/// One granted run of background time, so the coordinator does not depend on `BGTask`
struct BackgroundJob {
    var onExpire: (@escaping @Sendable () -> Void) -> Void
    var complete: (Bool) -> Void
}

@MainActor
protocol BackgroundTaskScheduling: AnyObject {
    func register(_ identifier: String, launch: @escaping @MainActor (BackgroundJob) -> Void)
    func submit(_ kind: BackgroundTaskKind, identifier: String, earliest: Date) throws
}

@MainActor
final class SystemBackgroundScheduler: BackgroundTaskScheduling {
    func register(_ identifier: String, launch: @escaping @MainActor (BackgroundJob) -> Void) {
        _ = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                launch(BackgroundJob(onExpire: { handler in task.expirationHandler = handler },
                                     complete: { task.setTaskCompleted(success: $0) }))
            }
        }
    }

    func submit(_ kind: BackgroundTaskKind, identifier: String, earliest: Date) throws {
        switch kind {
        case .refresh:
            let request = BGAppRefreshTaskRequest(identifier: identifier)
            request.earliestBeginDate = earliest
            try BGTaskScheduler.shared.submit(request)
        case .processing:
            let request = BGProcessingTaskRequest(identifier: identifier)
            request.earliestBeginDate = earliest
            request.requiresNetworkConnectivity = true
            request.requiresExternalPower = false
            try BGTaskScheduler.shared.submit(request)
        }
    }
}

/// Registers the app's background tasks and runs the refresh when the system grants time
@MainActor
final class BackgroundRefresh {
    typealias Work = @MainActor (_ deadline: Date) async -> Void

    private let scheduler: any BackgroundTaskScheduling
    private let bundleID: String
    private let work: Work
    private let now: @MainActor () -> Date

    init(scheduler: any BackgroundTaskScheduling, bundleID: String, work: @escaping Work,
         now: @escaping @MainActor () -> Date = { Date() }) {
        self.scheduler = scheduler
        self.bundleID = bundleID
        self.work = work
        self.now = now
    }

    func register() {
        for kind in BackgroundTaskKind.allCases {
            scheduler.register(kind.identifier(bundleID: bundleID)) { [weak self] job in self?.launch(kind, job) }
        }
    }

    /// Asks for the next run of every kind. A refusal (the simulator, background refresh switched off) is not an error.
    func schedule() {
        for kind in BackgroundTaskKind.allCases { schedule(kind) }
    }

    private func schedule(_ kind: BackgroundTaskKind) {
        try? scheduler.submit(kind, identifier: kind.identifier(bundleID: bundleID), earliest: now().addingTimeInterval(kind.interval))
    }

    @discardableResult
    func launch(_ kind: BackgroundTaskKind, _ job: BackgroundJob) -> Task<Void, Never> {
        schedule(kind)
        let deadline = now().addingTimeInterval(kind.budget)
        let work = self.work
        let task = Task { @MainActor in
            await work(deadline)
            // Why: an expired run has been told to stop, and what it left stays queued for the next run
            job.complete(!Task.isCancelled)
        }
        job.onExpire { task.cancel() }
        return task
    }
}

/// The refresh itself: sync the account, send what is queued and post the notifications for new mail
@MainActor
enum LiveBackgroundWork {
    static let baselineWait: TimeInterval = 5

    static func run(deadline: Date) async {
        let app = MailiOSApp.app
        await app.launched()
        guard let session = app.session else { return }
        let system = session.environment.system
        // Why: mail counts as new only against the inbox the notification service has already read
        await waitForBaselines(system.notifications, until: min(deadline, Date().addingTimeInterval(baselineWait)))
        _ = await session.refreshInBackground(until: deadline)
        await CloudSyncFeature.backgroundSync()
        await system.notifications?.flushNow()
        system.dockBadge?.refresh()
        await SystemFeature.widgets(for: session.environment).publishNow()
        // The badge model applies a change within a second
        try? await Task.sleep(for: .milliseconds(1_200))
    }

    static func waitForBaselines(_ service: NotificationService?, until limit: Date) async {
        guard let service else { return }
        while !service.hasBaselines, Date() < limit, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
