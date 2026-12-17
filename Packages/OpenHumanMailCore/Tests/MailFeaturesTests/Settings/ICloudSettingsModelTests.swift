import Foundation
import Testing
@testable import MailFeatures

@MainActor
private final class FakeICloudSource: ICloudSyncSource {
    var report: ICloudSyncReport
    var calls: [String] = []
    var deleteError: (any Error)?

    init(_ phase: ICloudSyncReport.Phase, lastSync: Date? = nil, errorMessage: String? = nil, parked: Int = 0) {
        report = ICloudSyncReport(phase: phase, lastSync: lastSync, errorMessage: errorMessage, parkedRecords: parked)
    }

    func syncNow() async { calls.append("syncNow") }
    func turnOffKeepLocal() async {
        calls.append("off")
        report.phase = .off
    }
    func turnOn() async {
        calls.append("on")
        report.phase = .starting
    }
    func deleteICloudCopy() async throws {
        calls.append("delete")
        if let deleteError { throw deleteError }
        report.phase = .off
    }
}

private struct DeleteFailure: LocalizedError {
    var errorDescription: String? { "iCloud isn't available right now." }
}

@MainActor
@Suite struct ICloudSettingsModelTests {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    private struct Controls: Equatable {
        var isOn: Bool
        var toggle: Bool
        var syncNow: Bool
        var resume: Bool
        var delete: Bool
    }

    private func controls(_ model: ICloudSettingsModel) -> Controls {
        Controls(isOn: model.isOn, toggle: model.canToggle, syncNow: model.canSyncNow, resume: model.canResume,
                 delete: model.canDelete)
    }

    @Test func eachStateShowsItsTextAndEnablesTheRightControls() {
        let cases: [(FakeICloudSource, ICloudStatusLine, Controls)] = [
            (FakeICloudSource(.notInBuild), ICloudStatusLine(text: ICloudSettingsModel.notInBuildText),
             Controls(isOn: false, toggle: false, syncNow: false, resume: false, delete: false)),
            (FakeICloudSource(.unavailable("Sign in to iCloud in Settings.")),
             ICloudStatusLine(text: "Unavailable", detail: "Sign in to iCloud in Settings.", tone: .warning),
             Controls(isOn: false, toggle: false, syncNow: false, resume: false, delete: false)),
            (FakeICloudSource(.off), ICloudStatusLine(text: "Off", detail: ICloudSettingsModel.offDetail),
             Controls(isOn: false, toggle: true, syncNow: false, resume: false, delete: true)),
            (FakeICloudSource(.off, errorMessage: "Couldn't delete the iCloud copy."),
             ICloudStatusLine(text: "Off", detail: "Couldn't delete the iCloud copy.", tone: .danger),
             Controls(isOn: false, toggle: true, syncNow: false, resume: false, delete: true)),
            (FakeICloudSource(.starting), ICloudStatusLine(text: "Starting…"),
             Controls(isOn: true, toggle: true, syncNow: false, resume: false, delete: false)),
            (FakeICloudSource(.syncing), ICloudStatusLine(text: "Syncing…"),
             Controls(isOn: true, toggle: true, syncNow: false, resume: false, delete: true)),
            (FakeICloudSource(.idle), ICloudStatusLine(text: "Up to date"),
             Controls(isOn: true, toggle: true, syncNow: true, resume: false, delete: true)),
            (FakeICloudSource(.idle, lastSync: now.addingTimeInterval(-300)), ICloudStatusLine(text: "Up to date · 5 min ago"),
             Controls(isOn: true, toggle: true, syncNow: true, resume: false, delete: true)),
            (FakeICloudSource(.needsAttention("Signed out of iCloud.")),
             ICloudStatusLine(text: "Paused", detail: "Signed out of iCloud.", tone: .warning),
             Controls(isOn: true, toggle: true, syncNow: false, resume: true, delete: true)),
            (FakeICloudSource(.failed("Sync didn't finish. It will try again.")),
             ICloudStatusLine(text: "Failed", detail: "Sync didn't finish. It will try again.", tone: .danger),
             Controls(isOn: true, toggle: true, syncNow: true, resume: false, delete: true)),
        ]
        for (source, line, expected) in cases {
            let model = ICloudSettingsModel(source: source, now: { self.now })
            #expect(model.status == line, "\(source.report.phase)")
            #expect(controls(model) == expected, "\(source.report.phase)")
        }
    }

    @Test func noServiceReadsAsNotInThisBuild() {
        let model = ICloudSettingsModel(source: nil)
        #expect(model.phase == .notInBuild && !model.isInBuild)
        #expect(model.status.text == "iCloud isn't available in this build")
        #expect(!model.canToggle && !model.canSyncNow && !model.canDelete && model.parkedCount == nil)
    }

    @Test func theLastSyncReadsInMinutesHoursAndDays() {
        let source = FakeICloudSource(.idle)
        let model = ICloudSettingsModel(source: source)
        let cases: [(TimeInterval, String)] = [(10, "just now"), (60, "1 min ago"), (7_200, "2 hours ago"),
                                               (86_400, "1 day ago"), (3 * 86_400, "3 days ago")]
        for (age, text) in cases {
            source.report.lastSync = now.addingTimeInterval(-age)
            #expect(model.status(at: now).text == "Up to date · " + text)
        }
    }

    @Test func theParkedCountShowsOnlyWhenSomethingWaits() {
        let source = FakeICloudSource(.idle)
        let model = ICloudSettingsModel(source: source)
        #expect(model.parkedCount == nil)
        source.report.parkedRecords = 3
        #expect(model.parkedCount == 3)
    }

    @Test func theSwitchTurnsOffKeepingLocalDataAndOnAgain() async {
        let source = FakeICloudSource(.idle)
        let model = ICloudSettingsModel(source: source)
        await model.setOn(false)
        #expect(source.calls == ["off"])
        #expect(!model.isOn && model.status.text == "Off")
        await model.setOn(false)
        #expect(source.calls == ["off"], "already off: nothing is asked again")
        await model.setOn(true)
        #expect(source.calls == ["off", "on"])
        #expect(!model.isWorking)
    }

    @Test func syncNowAndResumeCallTheServiceOnlyWhenOffered() async {
        let idle = FakeICloudSource(.idle)
        await ICloudSettingsModel(source: idle).syncNow()
        #expect(idle.calls == ["syncNow"])

        let syncing = FakeICloudSource(.syncing)
        await ICloudSettingsModel(source: syncing).syncNow()
        #expect(syncing.calls.isEmpty)

        let paused = FakeICloudSource(.needsAttention("The iCloud account changed."))
        let model = ICloudSettingsModel(source: paused)
        await model.syncNow()
        await model.resume()
        #expect(paused.calls == ["on"])
    }

    @Test func deletingAsksFirstAndCancelDoesNothing() async {
        let source = FakeICloudSource(.idle)
        let model = ICloudSettingsModel(source: source)
        model.requestDelete()
        #expect(model.confirmingDelete)
        model.cancelDelete()
        #expect(!model.confirmingDelete)
        await model.confirmDelete()
        #expect(source.calls.isEmpty, "nothing is deleted without a confirmation")
    }

    @Test func confirmingDeletesTheICloudCopyAndTurnsSyncOff() async {
        let source = FakeICloudSource(.idle)
        let model = ICloudSettingsModel(source: source)
        model.requestDelete()
        await model.confirmDelete()
        #expect(source.calls == ["delete"])
        #expect(!model.confirmingDelete && !model.isWorking)
        #expect(model.status == ICloudStatusLine(text: "Off", detail: ICloudSettingsModel.offDetail))
        #expect(model.visibleActionError == nil)
        #expect(ICloudSettingsModel.deleteConfirmMessage.contains("Everything on this device is kept."))
    }

    @Test func aFailedDeleteShowsWhyOnce() async {
        let source = FakeICloudSource(.idle)
        source.deleteError = DeleteFailure()
        let model = ICloudSettingsModel(source: source)
        model.requestDelete()
        await model.confirmDelete()
        #expect(model.visibleActionError == "iCloud isn't available right now.")

        source.report = ICloudSyncReport(phase: .failed("Couldn't delete the iCloud copy."),
                                         errorMessage: "Couldn't delete the iCloud copy.")
        source.deleteError = CancellationError()
        model.requestDelete()
        #expect(model.visibleActionError == nil, "asking again clears the old error")
        await model.confirmDelete()
        #expect(model.status.detail == "Couldn't delete the iCloud copy.")
        #expect(model.visibleActionError == nil, "the status line already says it")
    }

    @Test func deleteIsNotOfferedWhileStartingOrUnavailable() {
        for phase: ICloudSyncReport.Phase in [.starting, .unavailable("iCloud is restricted on this device."), .notInBuild] {
            let model = ICloudSettingsModel(source: FakeICloudSource(phase))
            model.requestDelete()
            #expect(!model.confirmingDelete, "\(phase)")
        }
    }
}
