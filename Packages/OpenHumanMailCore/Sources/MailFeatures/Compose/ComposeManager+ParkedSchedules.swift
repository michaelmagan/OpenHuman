import Foundation
import MailModel
import OpenHumanCore

/// A scheduled draft's send time, taken off in the store while a Discard or Delete of it waits in its undo window.
struct ParkedSchedule: Sendable {
    let draft: DraftKey
    let at: Date
    let condition: SendLaterCondition
    // A reminder chosen with the schedule, which waits for that send
    let reminder: PendingSendReminder?
}

extension ComposeManager {
    // Why: what keeps a due draft from going out during the undo window (`holdDraft`) lives in memory, and a crash or
    // force-quit inside the window loses it. The next launch would then send the draft the person had discarded, with
    // no undo. So the schedule comes off in the store when the window opens, through the same call "Send scheduled
    // now" makes, and Undo puts it back while its time is still ahead
    func parkSchedules(of keys: [DraftKey]) -> Task<[ParkedSchedule], Never>? {
        var unique: [DraftKey] = []
        for key in keys where !unique.contains(key) { unique.append(key) }
        guard !unique.isEmpty, environment.commands != nil else { return nil }
        let task = Task { [weak self] in await self?.unschedule(unique) ?? [] }
        track(Task { _ = await task.value })
        return task
    }

    private func unschedule(_ keys: [DraftKey]) async -> [ParkedSchedule] {
        guard let commands = environment.commands else { return [] }
        var parked: [ParkedSchedule] = []
        for key in keys {
            guard let row = await Self.first(environment.data.draft(key)) ?? nil, row.status == .scheduled,
                  let at = row.sendAt else { continue }
            let reminder = await scheduledReminder(of: key)
            do {
                try await commands.cancelScheduledSend(key)
            } catch {
                // The in-memory hold still keeps it from going out while Mail runs
                continue
            }
            parked.append(ParkedSchedule(draft: key, at: at, condition: row.sendCondition, reminder: reminder))
        }
        return parked
    }

    /// Puts back the schedules a Discard or Delete took off. A time no longer far enough ahead, or a schedule the store
    /// refused, leaves a plain draft; the counts say how many.
    func restoreParked(_ parked: [ParkedSchedule]) async -> (passed: Int, failed: Int) {
        var passed = 0
        var failed = 0
        for item in parked {
            guard item.at.timeIntervalSince(timing.now()) >= Self.restoreLead else {
                passed += 1
                forgetSending(draft: item.draft)
                continue
            }
            do {
                try await restoreSchedule(draft: item.draft, at: item.at, condition: item.condition)
            } catch {
                failed += 1
                forgetSending(draft: item.draft)
                continue
            }
            if let reminder = item.reminder { restoreScheduledReminder(reminder, sendAt: item.at) }
        }
        return (passed, failed)
    }

    /// What an Undo of a Discard (`deleted` false) or Delete says about schedules it could not put back, if any.
    static func unparkedNotice(passed: Int, failed: Int, deleted: Bool) -> ComposeSession.Notice? {
        if failed > 0 {
            return ComposeSession.Notice(.error, deleted
                ? String(localized: "Not deleted, but its schedule couldn't be put back. It's a draft now.")
                : String(localized: "Not discarded, but its schedule couldn't be put back. It's a draft now."))
        }
        guard passed > 0 else { return nil }
        return ComposeSession.Notice(.info, deleted
            ? String(localized: "Not deleted. Its scheduled time has passed, so it's a draft now.")
            : String(localized: "Not discarded. Its scheduled time has passed, so it's a draft now."))
    }

    /// Added to what a Discard or Delete that did not go through says, for schedules it took off and could not put
    /// back: those drafts stay, without a send time.
    static func unparkedSuffix(passed: Int, failed: Int) -> String? {
        let lost = passed + failed
        guard lost > 0 else { return nil }
        if lost > 1 {
            if failed == 0 { return String(localized: "Their scheduled times have passed, so those are drafts now.") }
            if passed == 0 { return String(localized: "\(lost) schedules couldn't be put back, so those are drafts now.") }
            return String(localized: "Some schedules couldn't be put back and others had passed, so those are drafts now.")
        }
        return failed > 0
            ? String(localized: "Its schedule couldn't be put back, so it's a draft now.")
            : String(localized: "Its scheduled time has passed, so it's a draft now.")
    }

    // A failure's text with what became of the schedules it took off
    static func failureText(_ text: String, passed: Int, failed: Int) -> String {
        guard let suffix = unparkedSuffix(passed: passed, failed: failed) else { return text }
        // An error's detail may end without a full stop
        let sentence = text.hasSuffix(".") ? text : text + "."
        return sentence + " " + suffix
    }

    // Undo of a Discard or Delete with no composer to show it: the notice goes to the window
    func postUnparkedNotice(passed: Int, failed: Int, deleted: Bool) {
        guard let notice = Self.unparkedNotice(passed: passed, failed: failed, deleted: deleted) else { return }
        if notice.kind == .error {
            environment.notices.post(notice.text, style: .error)
        } else {
            environment.notices.post(notice.text, style: .info, duration: NoticeCenter.infoDuration)
        }
    }
}
