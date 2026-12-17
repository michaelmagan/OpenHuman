import Foundation
import Testing
import OpenHumanCore

@Suite struct ReminderLabelTests {
    static let dec18_1400Z = Date(timeIntervalSince1970: 1_797_602_400)

    @Test func names() {
        let plain = ScheduleLabel(kind: .reminder, due: Self.dec18_1400Z)
        let noReply = ScheduleLabel(kind: .reminder, due: Self.dec18_1400Z, condition: .ifNoReply)
        #expect(plain.name == "OpenHuman/Reminder/20261218T1400Z")
        #expect(noReply.name == "OpenHuman/Reminder/20261218T1400Z-noreply")
        #expect(ScheduleLabel.someday().name == "OpenHuman/Reminder/Someday")
        #expect(ScheduleLabel.markerName(.reminder) == OHGmailLabels.reminder)
        #expect(ScheduleLabel.returnedName == OHGmailLabels.reminderReturned)
    }

    @Test func roundTripsEveryForm() {
        let labels = [
            ScheduleLabel(kind: .reminder, due: Self.dec18_1400Z),
            ScheduleLabel(kind: .reminder, due: Self.dec18_1400Z, condition: .ifNoReply),
            ScheduleLabel.someday(),
            ScheduleLabel(kind: .snoozed, due: Self.dec18_1400Z),
        ]
        for label in labels {
            let parsed = ScheduleLabel.parse(label.name)
            #expect(parsed == .schedule(label), "\(label.name)")
        }
    }

    @Test func legacySnoozeIsAPlainReminder() {
        guard case let .schedule(label) = ScheduleLabel.parse("OpenHuman/Snoozed/20261218T1400Z") else {
            Issue.record("legacy stamp did not parse")
            return
        }
        #expect(label.isReminder)
        #expect(label.condition == .always)
        #expect(label.kind == .snoozed)
        #expect(label.name == "OpenHuman/Snoozed/20261218T1400Z")
        #expect(!label.isSomeday)
    }

    @Test func legacyFarFutureSnoozeIsSomeday() {
        guard case let .schedule(label) = ScheduleLabel.parse("OpenHuman/Snoozed/99991231T0000Z") else {
            Issue.record("legacy someday did not parse")
            return
        }
        #expect(label.isSomeday)
        #expect(label.name == "OpenHuman/Snoozed/99991231T0000Z")
    }

    @Test func markerAndReturned() {
        #expect(ScheduleLabel.parse("OpenHuman/Reminder") == .marker(.reminder))
        #expect(ScheduleLabel.parse("OpenHuman/Reminder/Returned") == .returned)
        #expect(ScheduleLabel.isReminderFamily("OpenHuman/Reminder/Returned"))
        #expect(ScheduleLabel.isReminderFamily("OpenHuman/Snoozed"))
        #expect(!ScheduleLabel.isReminderFamily("OpenHuman/Scheduled/20261218T1400Z"))
        #expect(!ScheduleLabel.isReminderFamily("Work"))
    }

    @Test(arguments: [
        "OpenHuman/Reminder/Someday-noreply", "OpenHuman/Reminder/20261218T1400Z-noReply",
        "OpenHuman/Reminder/20261218T1400Z-", "OpenHuman/Reminder/99991231T0000Z", "OpenHuman/Reminder/returned",
        "OpenHuman/Reminder/someday", "OpenHuman/Reminder/", "OpenHuman/Snoozed/20261218T1400Z-noreply",
    ])
    func malformed(name: String) {
        if case .malformed = ScheduleLabel.parse(name) {} else {
            Issue.record("expected .malformed for \(name), got \(ScheduleLabel.parse(name))")
        }
    }

    @Test func orderingEarliestFirstPlainBeforeNoReply() {
        let noReply = ScheduleLabel(kind: .reminder, due: Self.dec18_1400Z, condition: .ifNoReply)
        let plain = ScheduleLabel(kind: .reminder, due: Self.dec18_1400Z)
        let later = ScheduleLabel(kind: .reminder, due: Self.dec18_1400Z.addingTimeInterval(60))
        let someday = ScheduleLabel.someday()
        #expect([someday, later, noReply, plain].sorted() == [plain, noReply, later, someday])
    }

    @Test func remindersAcrossBothPrefixes() {
        let names = [
            "INBOX", "OpenHuman/Reminder", "OpenHuman/Reminder/Returned", "OpenHuman/Reminder/20261219T0800Z-noreply",
            "OpenHuman/Snoozed/20261218T1400Z", "OpenHuman/Scheduled/20261001T0000Z", "OpenHuman/Reminder/Someday",
        ]
        let expected = [
            "OpenHuman/Snoozed/20261218T1400Z", "OpenHuman/Reminder/20261219T0800Z-noreply", "OpenHuman/Reminder/Someday",
        ]
        #expect(ScheduleLabel.reminders(in: names).map(\.name) == expected)
    }

    @Test func conditionIsDroppedOutsideTimedReminders() {
        #expect(ScheduleLabel(kind: .snoozed, due: Self.dec18_1400Z, condition: .ifNoReply).condition == .always)
        #expect(ScheduleLabel(kind: .reminder, due: ScheduleLabel.somedayDue, condition: .ifNoReply).condition == .always)
    }
}

@Suite struct AutomatedSenderTests {
    @Test(arguments: ["noreply@x.com", "No-Reply@x.com", "notifications@github.com", "donotreply@bank.com",
                      "bounce-123@lists.example.com"])
    func automated(address: String) {
        #expect(AutomatedSender.isAutomated(address))
        #expect(AutomatedSender.isAutomatedReply(from: address))
    }

    @Test(arguments: ["mailer-daemon@googlemail.com", "postmaster@example.com"])
    func bouncesCountAsReplies(address: String) {
        #expect(AutomatedSender.isAutomated(address))
        #expect(AutomatedSender.isBounce(address))
        #expect(!AutomatedSender.isAutomatedReply(from: address))
    }

    @Test(arguments: ["ana@example.com", "reply@example.com", "team-list@example.com"])
    func people(address: String) {
        #expect(!AutomatedSender.isAutomatedReply(from: address))
    }
}
