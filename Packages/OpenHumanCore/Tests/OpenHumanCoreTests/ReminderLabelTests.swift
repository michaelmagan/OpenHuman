import Foundation
import Testing
import OpenHumanCore

@Suite struct ReminderLabelTests {
    static let due = Date(timeIntervalSince1970: 1_791_795_600)
    static let set = due.addingTimeInterval(-3 * 86_400 - 120)

    @Test func alwaysReminderNameRoundTrips() {
        let label = ScheduleLabel(kind: .reminder, due: Self.due.addingTimeInterval(30))
        #expect(label.name == "OpenHuman/Reminder/20261012T0900Z")
        #expect(ScheduleLabel.parse(label.name) == .schedule(ScheduleLabel(kind: .reminder, due: Self.due)))
        #expect(ScheduleLabel.parse(OHGmailLabels.reminder) == .marker(.reminder))
        #expect(ScheduleLabel.parse("OpenHuman/Reminder/soon") == .malformed(.reminder))
    }

    @Test func ifNoReplyNameCarriesTheSetStamp() {
        let label = ScheduleLabel(kind: .reminderIfNoReply, due: Self.due, setAt: Self.set)
        #expect(label.name == "OpenHuman/ReminderIfNoReply/20261012T0900Z-20261009T0858Z")
        #expect(ScheduleLabel.parse(label.name) == .schedule(label))
        guard case let .schedule(parsed) = ScheduleLabel.parse(label.name) else {
            Issue.record("not parsed")
            return
        }
        #expect(parsed.setAt == ScheduleStamp.floorToMinute(Self.set))
        #expect(ScheduleLabel.parse("OpenHuman/ReminderIfNoReply/20261012T0900Z") == .malformed(.reminderIfNoReply))
        #expect(ScheduleLabel.parse("OpenHuman/ReminderIfNoReply/20261012T0900Z-x") == .malformed(.reminderIfNoReply))
        #expect(ScheduleLabel.parse(OHGmailLabels.reminderIfNoReply) == .marker(.reminderIfNoReply))
    }

    @Test func theKindsDoNotShadowEachOther() {
        #expect(ScheduleLabel.parse("OpenHuman/ReminderIfNoReply/20261012T0900Z-20261009T0858Z") != .notOurs)
        #expect(ScheduleLabel.parse("OpenHuman/Reminders") == .notOurs)
        let names = ["OpenHuman/Reminder/20261012T1000Z", "OpenHuman/Reminder/20261012T0900Z", "OpenHuman/Snoozed/20261012T0800Z"]
        #expect(ScheduleLabel.schedules(.reminder, in: names).map(\.name) == [names[1], names[0]])
    }

    @Test func idsMatchAcrossInstallsAndIgnoreEmailCase() {
        let a = ReminderIdentity.id(accountEmail: "Me@Example.com", gmailThreadID: "t1", labelName: "OpenHuman/Reminder/20261012T0900Z")
        let b = ReminderIdentity.id(accountEmail: "me@example.com", gmailThreadID: "t1", labelName: "OpenHuman/Reminder/20261012T0900Z")
        let other = ReminderIdentity.id(accountEmail: "me@example.com", gmailThreadID: "t2", labelName: "OpenHuman/Reminder/20261012T0900Z")
        #expect(a == b && a != other)
        #expect(ReminderIdentity.isDerived(a))
        #expect(!ReminderIdentity.isDerived(UUID().uuidString))
        #expect(!ReminderIdentity.isDerived("not-a-uuid"))
    }

    @Test func uuidV5MatchesTheRfcVector() {
        let dns = UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8")!
        #expect(ReminderIdentity.uuidV5(namespace: dns, name: "python.org").lowercased() == "886313e1-3b8a-5372-9b90-0c9aee199e5d")
    }
}
