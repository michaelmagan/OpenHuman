import Foundation
import MailModel
import OpenHumanCore
import Testing
@testable import MailActions

@Suite struct OneConversationRulesTests {
    func key(_ row: Int64) -> ThreadKey {
        ThreadKey(account: AccountID(1), rowID: row, gmailThreadID: GmailThreadID("t\(row)"))
    }

    func context(checked: [ThreadKey], cursor: ThreadKey, location: MailLocation = .system(.inbox),
                 canWrite: Bool = true) -> ActionContext {
        var c = ActionContext(scope: .list, account: AccountID(1), accountCount: 1, location: location,
                              selection: checked.isEmpty ? [cursor] : checked, checkedCount: checked.count,
                              focusedThread: cursor, hasRows: true, canWrite: canWrite)
        c.sender = "bob@example.com"
        c.targets = TargetState(anyScheduled: true, autoLabel: "pitch")
        return c
    }

    func availability(_ id: ActionID, _ c: ActionContext) throws -> ActionAvailability {
        ActionRules.availability(try #require(ActionCatalog.descriptor(id)), in: c)
    }

    var gated: [ActionID] {
        [.blockSender, .moveToOther, .classificationNotImportant, .classificationMarkImportant,
         .classificationSetLabel(ActionID.classificationLabelCategories[0]), .autoLabelWrong, .cancelScheduledSend,
         .rescheduleSend, .sendScheduledNow]
    }

    @Test func correctionsAndSendsRefuseWhenTheCheckedRowIsNotTheCursor() throws {
        let checkedElsewhere = context(checked: [key(1)], cursor: key(5))
        for id in gated {
            let title = try #require(ActionCatalog.descriptor(id)).title
            #expect(try availability(id, checkedElsewhere) == .disabled(.needs(action: title, context: "nothing else is checked")),
                    "\(id)")
            #expect(try availability(id, context(checked: [], cursor: key(5))) == .enabled, "\(id) with no checks")
            #expect(try availability(id, context(checked: [key(5)], cursor: key(5))) == .enabled, "\(id) on the checked cursor")
        }
        let several = context(checked: [key(1), key(5)], cursor: key(5))
        #expect(try availability(.classificationNotImportant, several) != .enabled)
        #expect(DisabledReason.needs(action: "Not important", context: "nothing else is checked").description
                == "Not important only works when nothing else is checked")
    }

    @Test func correctionsStayUsableWhenWritingIsOff() throws {
        let readOnly = context(checked: [], cursor: key(5), canWrite: false)
        for id: ActionID in [.classificationNotImportant, .classificationMarkImportant, .autoLabelWrong,
                             .classificationSetLabel(ActionID.classificationLabelCategories[0])] {
            #expect(try availability(id, readOnly) == .enabled, "\(id)")
        }
    }

    @Test func readOnlyAndComposeActionsStillUseTheCursorRow() throws {
        let checkedElsewhere = context(checked: [key(1), key(3)], cursor: key(5))
        for id: ActionID in [.explainPlacement, .reply, .forward, .classificationRuleFromThread] {
            #expect(try availability(id, checkedElsewhere) == .enabled, "\(id)")
        }
    }
}
