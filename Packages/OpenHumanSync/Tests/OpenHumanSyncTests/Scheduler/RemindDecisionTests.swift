import Foundation
import OpenHumanCore
import OpenHumanGmail
import Testing
@testable import OpenHumanSync

@Suite struct RemindDecisionTests {
    private typealias M = RemindDecision.Message
    private let due = Date(timeIntervalSince1970: 1_791_795_600)
    private var before: Date { due.addingTimeInterval(-60) }
    private var plain: ScheduleLabel { ScheduleLabel(kind: .reminder, due: due) }
    private var noReply: ScheduleLabel { ScheduleLabel(kind: .reminder, due: due, condition: .ifNoReply) }

    private func message(_ id: String, _ minute: Int64, _ labels: Set<String>, mine: Bool? = false,
                         automated: Bool = false, mid: Int64? = nil) -> M {
        M(id: id, internalDate: minute * 60_000, mid: mid, labels: labels, isFromMe: mine, automated: automated)
    }

    private func held(_ stamp: ScheduleLabel) -> M { message("a", 1, [stamp.name, OHGmailLabels.reminder]) }

    @Test func aDueReminderFiresOnEveryVisibleMessage() {
        let stamp = plain
        let draft = message("d", 3, ["DRAFT"])
        let action = RemindDecision.decide(stamp: stamp, messages: [held(stamp), draft, message("t", 2, ["TRASH"])],
                                           now: due)
        #expect(action == .fire(remove: [stamp.name], messageIDs: ["a"]))
    }

    @Test func notDueAndUntouchedDoesNothing() {
        let stamp = plain
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp)], now: before) == .nothing)
    }

    @Test func aReplyEndsAnOnlyIfNoReplyReminderAndLeavesTheInboxAlone() {
        let stamp = noReply
        // The reply was read and archived elsewhere: it stays archived, and nothing adds INBOX back
        let reply = message("r", 2, ["UNREAD"])
        let action = RemindDecision.decide(stamp: stamp, messages: [held(stamp), reply], now: before)
        #expect(action == .cancel(remove: [stamp.name], messageIDs: ["a"]))
        let late = RemindDecision.decide(stamp: stamp, messages: [held(stamp), reply], now: due)
        #expect(late == action, "a reply wins over the due time")
    }

    @Test func aReplyBringsAPlainReminderBackEarlyAndTheReminderStays() {
        let stamp = plain
        let reply = message("r", 2, ["INBOX", "UNREAD"])
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp), reply], now: before) == .returnedEarly)
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp), reply], now: due)
            == .fire(remove: [stamp.name], messageIDs: ["a", "r"]))
    }

    @Test func ownAndAutomatedMessagesAreNotReplies() {
        let stamp = noReply
        let mine = message("m", 2, ["SENT"], mine: true)
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp), mine], now: before) == .nothing)
        let auto = message("o", 3, ["INBOX", "UNREAD"], automated: true)
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp), auto], now: before) == .rehide(messageIDs: ["o"]))
        let unknown = message("u", 3, ["INBOX"], mine: nil)
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp), unknown], now: before)
            == .cancel(remove: [stamp.name], messageIDs: ["a"]), "a message not known here counts as a reply")
    }

    @Test func aSentMessageNotSyncedHereIsTheUsersOwnNotAReply() {
        let stamp = noReply
        let sentElsewhere = message("s", 2, ["SENT"], mine: nil)
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp), sentElsewhere], now: before) == .nothing)
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp), sentElsewhere], now: due)
            == .fire(remove: [stamp.name], messageIDs: ["a", "s"]))
    }

    @Test func movedToTheInboxOutsideOpenHumanEndsTheReminder() {
        let stamp = plain
        var moved = held(stamp)
        moved.labels.insert("INBOX")
        #expect(RemindDecision.decide(stamp: stamp, messages: [moved], now: before)
            == .cancelledElsewhere(remove: [stamp.name], messageIDs: ["a"]))
    }

    @Test func extraStampsAreNormalizedToTheOneBeingRun() {
        let stamp = plain
        let other = ScheduleLabel(kind: .reminder, due: due.addingTimeInterval(3_600)).name
        let legacy = ScheduleLabel(kind: .snoozed, due: due.addingTimeInterval(7_200)).name
        let messages = [held(stamp), message("b", 0, [other, legacy])]
        #expect(RemindDecision.stampNames(in: messages) == [stamp.name, legacy, other].sorted())
        #expect(RemindDecision.decide(stamp: stamp, messages: messages, now: before)
            == .normalize(keep: stamp.name, remove: [legacy, other].sorted(), messageIDs: ["a", "b"]))
    }

    @Test func somedayNeverComesDue() {
        let stamp = ScheduleLabel.someday()
        let farFuture = Date(timeIntervalSince1970: 300_000_000_000)
        #expect(RemindDecision.decide(stamp: stamp, messages: [held(stamp)], now: farFuture) == .nothing)
    }

    @Test func theAnchorIsTheNewestMessageWithTheStampAndTiesUseTheRowID() {
        let stamp = noReply
        let first = message("a", 1, [stamp.name], mid: 1)
        let second = message("b", 1, [stamp.name], mid: 2)
        #expect(RemindDecision.anchor(for: stamp.name, in: [second, first])?.id == "b")
        let sameMinuteReply = message("r", 1, ["INBOX"], mid: 3)
        #expect(RemindDecision.decide(stamp: stamp, messages: [first, second, sameMinuteReply], now: before)
            == .cancel(remove: [stamp.name], messageIDs: ["a", "b"]))
        let olderReply = message("o", 1, ["INBOX"], mid: 0)
        #expect(RemindDecision.decide(stamp: stamp, messages: [first, second, olderReply], now: before)
            == .cancelledElsewhere(remove: [stamp.name], messageIDs: ["a", "b"]))
    }

    @Test func aLegacySnoozeRunsLikeAPlainReminder() {
        let stamp = ScheduleLabel(kind: .snoozed, due: due)
        let messages = [message("a", 1, [stamp.name, OHGmailLabels.snoozed])]
        #expect(RemindDecision.decide(stamp: stamp, messages: messages, now: due) == .fire(remove: [stamp.name], messageIDs: ["a"]))
    }
}

@Suite struct ReplyClassifierTests {
    private func message(from: String = "Bob <bob@example.com>", _ headers: [(String, String)] = [],
                         mimeType: String = "text/plain", parts: [GmailMessagePart]? = nil) -> GmailMessage {
        let list = [GmailHeader(name: "From", value: from)] + headers.map { GmailHeader(name: $0.0, value: $0.1) }
        return GmailMessage(id: "m", payload: GmailMessagePart(mimeType: mimeType, headers: list, parts: parts))
    }

    @Test func aPersonIsAReply() {
        #expect(!ReplyClassifier.isAutomated(message()))
        #expect(!ReplyClassifier.isAutomated(message([("Auto-Submitted", "no")])))
    }

    @Test func autoReplyHeadersAreAutomated() {
        #expect(ReplyClassifier.isAutomated(message([("Auto-Submitted", "auto-replied")])))
        #expect(ReplyClassifier.isAutomated(message([("x-autoreply", "yes")])))
        #expect(ReplyClassifier.isAutomated(message([("X-Autorespond", "1")])))
        #expect(ReplyClassifier.isAutomated(message([("Precedence", "auto_reply")])))
        #expect(!ReplyClassifier.isAutomated(message([("Precedence", "bulk")])))
    }

    @Test func noReplySendersAndCalendarResponsesAreAutomated() {
        #expect(ReplyClassifier.isAutomated(message(from: "Service <no-reply@example.com>")))
        #expect(ReplyClassifier.isAutomated(message(from: "notifications@example.com")))
        #expect(ReplyClassifier.isAutomated(message(mimeType: "text/calendar")))
        let invite = GmailMessagePart(mimeType: "text/calendar")
        #expect(ReplyClassifier.isAutomated(message(mimeType: "multipart/mixed", parts: [GmailMessagePart(mimeType: "text/plain"), invite])))
        #expect(ReplyClassifier.isAutomated(sender: "noreply@example.com"))
        #expect(!ReplyClassifier.isAutomated(sender: "bob@example.com"))
    }

    @Test func bouncesAndDeliveryReportsAreReplies() {
        #expect(!ReplyClassifier.isAutomated(message(from: "Mail Delivery Subsystem <mailer-daemon@example.com>",
                                                     [("Auto-Submitted", "auto-replied")])))
        #expect(!ReplyClassifier.isAutomated(message(from: "postmaster@example.com")))
        #expect(!ReplyClassifier.isAutomated(message(from: "relay@example.com", [("Auto-Submitted", "auto-generated")],
                                                     mimeType: "multipart/report")))
        #expect(!ReplyClassifier.isAutomated(sender: "mailer-daemon@example.com"))
    }
}
