import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

/// A reminder returned by one device must never undo what another device did to it since.
@Suite struct ReminderDrainerTests {
    private struct Remind {
        var stamp: String
        var stampID: String
        var markerID: String
        var messages: [String]
    }

    private func remindOnServer(_ h: WriteHarness, _ thread: String, until: Date) async throws -> Remind {
        let stamp = ScheduleLabel(kind: .reminder, due: until).name
        var marker = await h.gmail.labelID(named: OHGmailLabels.reminder)
        if marker == nil { marker = await h.gmail.addUserLabel(OHGmailLabels.reminder) }
        var stampID = await h.gmail.labelID(named: stamp)
        if stampID == nil { stampID = await h.gmail.addUserLabel(stamp) }
        let markerKey = try #require(marker)
        let stampKey = try #require(stampID)
        let messages = await h.gmail.messageIDs(inThread: thread)
        for message in messages {
            await h.gmail.modifyLabels(messageID: message, add: [markerKey, stampKey], remove: ["INBOX"])
        }
        return Remind(stamp: stamp, stampID: stampKey, markerID: markerKey, messages: messages)
    }

    private func queueFire(_ h: WriteHarness, _ thread: String, _ r: Remind) throws -> OperationID {
        let receipt = try h.store.fireReminderLabels(try h.ref(thread), removeNames: [r.stamp],
                                                     messageIDs: r.messages.map { GmailMessageID($0) }, now: h.clock.now)
        return try #require(receipt.operationIDs.last)
    }

    private func moveElsewhere(_ h: WriteHarness, _ r: Remind, to later: Date) async -> String {
        let name = ScheduleLabel(kind: .reminder, due: later).name
        let id = await h.gmail.addUserLabel(name)
        for message in r.messages {
            await h.gmail.modifyLabels(messageID: message, add: [id], remove: [r.stampID, "INBOX"])
        }
        return id
    }

    @Test func aDueReminderReturnsTheThreadWithTheReminderMarker() async throws {
        let h = try await WriteHarness()
        let thread = h.threads[0]
        let r = try await remindOnServer(h, thread, until: testNow)
        try await h.syncer.sync(reason: "test")
        let fire = try queueFire(h, thread, r)
        await h.drainer(api: try h.client).drainOnce()
        #expect(try h.store.operation(fire)?.status == .succeeded)
        let labels = await h.serverLabels(ofThread: thread)
        let returned = try #require(await h.gmail.labelID(named: OHGmailLabels.reminderReturned))
        #expect(labels.contains("INBOX") && labels.contains("UNREAD") && labels.contains(returned))
        #expect(!labels.contains(r.stampID) && !labels.contains(r.markerID))
    }

    @Test func aReminderMovedOnAnotherDeviceIsNotReturnedByTheLiveCheck() async throws {
        let h = try await WriteHarness()
        let thread = h.threads[0]
        let r = try await remindOnServer(h, thread, until: testNow)
        try await h.syncer.sync(reason: "test")
        let fire = try queueFire(h, thread, r)
        // The other device moved the reminder to tomorrow; this device has not synced that yet
        let later = await moveElsewhere(h, r, to: testNow.addingTimeInterval(86_400))
        await h.drainer(api: try h.client).drainOnce()
        let op = try #require(try h.store.operation(fire))
        #expect(op.status == .cancelled && op.lastErrorCode == "superseded")
        let labels = await h.serverLabels(ofThread: thread)
        #expect(!labels.contains("INBOX") && labels.contains(later))
        #expect(await h.gmail.callCount(.getLabel) >= 1, "the new stamp's name was looked up")
    }

    @Test func aReminderEndedElsewhereAndSyncedIsCancelledWithoutAskingGmail() async throws {
        let h = try await WriteHarness()
        let thread = h.threads[0]
        let r = try await remindOnServer(h, thread, until: testNow)
        try await h.syncer.sync(reason: "test")
        let fire = try queueFire(h, thread, r)
        for message in r.messages {
            await h.gmail.modifyLabels(messageID: message, remove: [r.stampID, r.markerID])
        }
        try await h.syncer.sync(reason: "test")
        let threadCalls = await h.gmail.callCount(.getThread)
        await h.drainer(api: try h.client).drainOnce()
        let op = try #require(try h.store.operation(fire))
        #expect(op.status == .cancelled && op.lastErrorCode == "superseded")
        #expect(await h.gmail.callCount(.getThread) == threadCalls)
        #expect(!(await h.serverLabels(ofThread: thread)).contains("INBOX"))
    }

    @Test func aReRemindInTheMomentOfTheReturnIsPutBack() async throws {
        let h = try await WriteHarness()
        let thread = h.threads[0]
        let r = try await remindOnServer(h, thread, until: testNow)
        try await h.syncer.sync(reason: "test")
        let fire = try queueFire(h, thread, r)
        let laterName = ScheduleLabel(kind: .reminder, due: testNow.addingTimeInterval(86_400)).name
        let later = await h.gmail.addUserLabel(laterName)
        let messages = r.messages, stampID = r.stampID
        // The other device re-reminds right after this device's live check and before its change lands
        await h.gmail.afterNext(.getThread) { gmail in
            for message in messages { gmail.modifyLabels(messageID: message, add: [later], remove: [stampID, "INBOX"]) }
        }
        let drainer = h.drainer(api: try h.client)
        await drainer.drainOnce()
        #expect(try h.store.operation(fire)?.status == .succeeded)
        await drainer.drainOnce()
        let repairs = try h.ops().filter { op in
            guard op.origin == .scheduler, case let .modifyLabels(_, _, remove, _) = op.payload else { return false }
            return remove.contains(GmailLabelID("INBOX"))
        }
        #expect(repairs.count == 1)
        let labels = await h.serverLabels(ofThread: thread)
        let returned = try #require(await h.gmail.labelID(named: OHGmailLabels.reminderReturned))
        #expect(!labels.contains("INBOX") && labels.contains(later) && labels.contains(r.markerID))
        #expect(!labels.contains(returned))
    }

    @Test func onlyReminderLabelChangesCountAsReminderBookkeeping() async throws {
        let h = try await WriteHarness()
        try h.store.upsertLabels([
            LabelUpsert(gmailLabelID: GmailLabelID("Label_mark"), name: OHGmailLabels.reminder, type: "user"),
            LabelUpsert(gmailLabelID: GmailLabelID("Label_stamp"), name: "OpenHuman/Reminder/20261012T0900Z", type: "user"),
            LabelUpsert(gmailLabelID: GmailLabelID("Label_ret"), name: OHGmailLabels.reminderReturned, type: "user"),
            LabelUpsert(gmailLabelID: GmailLabelID("Label_user"), name: "Projects", type: "user"),
        ], account: h.account, removeMissing: false)
        let drainer = h.drainer(api: try h.client)
        func op(add: [String], remove: [String], names: [String] = [], origin: OperationOrigin = .scheduler) -> OperationItem {
            let payload = OperationPayload.modifyLabels(ids: [], add: add.map { GmailLabelID($0) },
                                                        remove: remove.map { GmailLabelID($0) }, addNames: names)
            return OperationItem(id: OperationID(rawValue: 1), accountID: h.account, kind: .modifyLabels, payload: payload,
                                 status: .inFlight, attempts: 0, notBefore: testNow, nextRetryAt: testNow, origin: origin,
                                 createdAt: testNow, updatedAt: testNow)
        }
        let fire = await drainer.reminderOp(op(add: ["INBOX", "UNREAD", "Label_ret"], remove: ["Label_stamp", "Label_mark"]))
        #expect(fire == .stamps(["Label_stamp"], returns: true))
        let firstFire = await drainer.reminderOp(op(add: ["INBOX"], remove: ["Label_stamp"], names: [OHGmailLabels.reminderReturned]))
        #expect(firstFire == .stamps(["Label_stamp"], returns: true))
        let mixed = await drainer.reminderOp(op(add: ["INBOX"], remove: ["Label_mark", "Label_user"]))
        #expect(mixed == nil)
        let user = await drainer.reminderOp(op(add: [], remove: ["Label_stamp"], origin: .app))
        #expect(user == nil, "the user's own changes always go out")
        let rehide = await drainer.reminderOp(op(add: [], remove: ["INBOX"]))
        #expect(rehide == .rehide)
    }

    @Test func allowedOnlyWhileTheStampIsThereAndNoOtherStampIs() async throws {
        let h = try await WriteHarness()
        try h.store.upsertLabels([
            LabelUpsert(gmailLabelID: GmailLabelID("Label_s9"), name: "OpenHuman/Reminder/20261012T0900Z", type: "user"),
            LabelUpsert(gmailLabelID: GmailLabelID("Label_s10"), name: "OpenHuman/Reminder/20261012T1000Z", type: "user"),
            LabelUpsert(gmailLabelID: GmailLabelID("Label_mark"), name: OHGmailLabels.reminder, type: "user"),
        ], account: h.account, removeMissing: false)
        let drainer = h.drainer(api: try h.client)
        let fire = OperationDrainer.ReminderOp.stamps(["Label_s9"], returns: true)
        let clear = OperationDrainer.ReminderOp.stamps(["Label_s9"], returns: false)
        let still = await drainer.reminderOpAllowed(fire, threadLabels: ["Label_s9", "Label_mark"], unknownIsStamp: false)
        #expect(still)
        let gone = await drainer.reminderOpAllowed(fire, threadLabels: ["Label_mark", "INBOX"], unknownIsStamp: false)
        #expect(!gone)
        let moved = await drainer.reminderOpAllowed(fire, threadLabels: ["Label_s9", "Label_s10"], unknownIsStamp: false)
        #expect(!moved, "another device added a later stamp")
        let normalize = await drainer.reminderOpAllowed(clear, threadLabels: ["Label_s9", "Label_s10"], unknownIsStamp: false)
        #expect(normalize)
        let unknown = await drainer.reminderOpAllowed(fire, threadLabels: ["Label_s9", "Label_new"], unknownIsStamp: true)
        #expect(!unknown, "a label this device cannot name counts as a new stamp")
        let rehide = await drainer.reminderOpAllowed(.rehide, threadLabels: ["INBOX"], unknownIsStamp: false)
        #expect(!rehide, "nothing to keep hidden once the reminder is gone")
    }
}
