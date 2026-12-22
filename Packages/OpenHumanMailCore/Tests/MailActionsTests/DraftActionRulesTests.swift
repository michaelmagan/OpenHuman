import Foundation
import MailModel
import OpenHumanCore
import Testing
@testable import MailActions

@Suite struct DraftActionRulesTests {
    let key = ThreadKey(account: AccountID(1), rowID: 1, gmailThreadID: GmailThreadID("t1"))

    func context(_ location: MailLocation, targets: TargetState = TargetState(), scope: ActionScope = .list) -> ActionContext {
        ActionContext(scope: scope, account: AccountID(1), accountCount: 1, location: location, selection: [key],
                      focusedThread: key, targets: targets, hasRows: true)
    }

    func availability(_ id: ActionID, _ c: ActionContext) -> ActionAvailability {
        ActionRules.availability(ActionCatalog.descriptor(id)!, in: c)
    }

    @Test func theEntriesAreInTheCatalogWithTheirEffectsAndModules() throws {
        let open = try #require(ActionCatalog.descriptor(.openDraft))
        #expect(open.effect == .view && open.module == nil && open.scopes == [.list, .reader])
        let reschedule = try #require(ActionCatalog.descriptor(.rescheduleSend))
        #expect(reschedule.effect == .external && reschedule.module == .sendLater)
        let cancel = try #require(ActionCatalog.descriptor(.cancelScheduledSend))
        #expect(cancel.effect == .mail && cancel.module == .sendLater)
        for descriptor in [open, reschedule, cancel] {
            #expect(descriptor.defaultBindings.isEmpty, "no key: ↵ in Drafts and Scheduled, the palette, the bar")
            #expect(descriptor.cliCommand == nil && descriptor.target == .focusedThread && descriptor.appearsInPalette)
            #expect(descriptor.category == .thread)
        }
        #expect(ActionCatalog.descriptors(module: .sendLater).map(\.id).contains(.cancelScheduledSend))
    }

    @Test func shownWhereARowHasADraftOrAScheduledSendAndInDraftsAndScheduled() {
        let inbox = context(.system(.inbox))
        #expect(availability(.openDraft, inbox) == .hidden)
        #expect(availability(.cancelScheduledSend, inbox) == .hidden)
        #expect(availability(.rescheduleSend, inbox) == .hidden)
        #expect(availability(.openDraft, context(.system(.inbox), targets: TargetState(anyDraft: true))) == .enabled)
        let scheduledRow = context(.system(.inbox), targets: TargetState(anyScheduled: true))
        #expect(availability(.cancelScheduledSend, scheduledRow) == .enabled)
        #expect(availability(.rescheduleSend, scheduledRow) == .enabled)
        #expect(availability(.openDraft, scheduledRow) == .enabled)
        #expect(availability(.openDraft, context(.system(.drafts))) == .enabled)
        #expect(availability(.cancelScheduledSend, context(.system(.drafts))) == .hidden, "not every draft is scheduled")
        #expect(availability(.openDraft, context(.system(.scheduled))) == .enabled)
        #expect(availability(.cancelScheduledSend, context(.system(.scheduled))) == .enabled)
        #expect(availability(.rescheduleSend, context(.system(.scheduled), scope: .reader)) == .enabled)
        #expect(availability(.cancelScheduledSend, context(.system(.scheduled), scope: .composer)) == .hidden,
                "the composer has its own Cancel on the Sends at line")
    }

    @Test func sendNowIsForOneScheduledDraft() throws {
        let descriptor = try #require(ActionCatalog.descriptor(.sendScheduledNow))
        #expect(descriptor.effect == .external && descriptor.module == .sendLater && descriptor.defaultBindings.isEmpty)
        #expect(descriptor.target == .focusedThread && descriptor.title == "Send now…")
        #expect(availability(.sendScheduledNow, context(.system(.inbox))) == .hidden)
        #expect(availability(.sendScheduledNow, context(.system(.drafts))) == .hidden, "not every draft is scheduled")
        let scheduledDraft = context(.system(.drafts), targets: TargetState(anyScheduled: true))
        #expect(availability(.sendScheduledNow, scheduledDraft) == .enabled)
        var twoChecked = scheduledDraft
        twoChecked.selection = [key, ThreadKey(account: AccountID(1), rowID: 2, gmailThreadID: GmailThreadID("t2"))]
        #expect(availability(.sendScheduledNow, twoChecked) == .hidden, "one draft at a time")
        var noPort = scheduledDraft
        noPort.canWrite = false
        #expect(availability(.sendScheduledNow, noPort) == .disabled(.unavailable("Send now…")))
    }

    @Test(arguments: [MailLocation.system(.drafts), .system(.scheduled)])
    func conversationActionsAreRefusedInDraftLists(_ location: MailLocation) throws {
        var c = context(location, targets: TargetState(anyUnread: true, anySnoozed: true, anyReminder: true))
        c.selection = [key, ThreadKey(account: AccountID(1), rowID: 2, gmailThreadID: GmailThreadID("t2"))]
        for id: ActionID in [.markDone, .moveToInbox, .spam, .toggleRead, .label, .move, .createLabel, .snooze,
                             .unsnooze, .remind, .clearReminder] {
            let descriptor = try #require(ActionCatalog.descriptor(id))
            #expect(availability(id, c) == .disabled(.unavailable(descriptor.title)), "\(id) in \(location)")
        }
        let refused = ActionAvailability.disabled(.unavailable("Mark done"))
        #expect(refused.reason?.announces == true, "e says it isn't available here instead of doing nothing")
        #expect(availability(.notSpam, c) == .hidden, "still hidden outside Spam")
        #expect(availability(.removeLabel, c) == .hidden, "still hidden outside a label")
        #expect(availability(.trash, c) == .enabled, "Delete discards the drafts")
        #expect(availability(.toggleStar, c) == .enabled)
        #expect(availability(.openDraft, c) == .enabled)
    }

    @Test func conversationActionsStayInOtherLists() {
        for location: MailLocation in [.system(.inbox), .system(.sent), .system(.allMail), .system(.starred)] {
            #expect(availability(.markDone, context(location)) == .enabled, "\(location)")
            #expect(availability(.toggleRead, context(location)) == .enabled, "\(location)")
        }
        #expect(ActionRules.isDraftList(.system(.drafts)) && ActionRules.isDraftList(.system(.scheduled)))
        #expect(!ActionRules.isDraftList(.system(.inbox)) && !ActionRules.isDraftList(nil))
    }

    @Test func withoutAWritePortOnlyTheOpeningWorks() {
        var noPort = context(.system(.scheduled))
        noPort.canWrite = false
        #expect(availability(.cancelScheduledSend, noPort) == .disabled(.unavailable("Cancel scheduled send")))
        #expect(availability(.openDraft, noPort) == .enabled)
    }
}
