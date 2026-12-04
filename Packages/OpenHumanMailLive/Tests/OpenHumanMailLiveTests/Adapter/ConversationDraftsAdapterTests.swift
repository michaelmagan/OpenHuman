import Foundation
import MailModel
import OpenHumanCore
import OpenHumanStore
import Testing
@testable import OpenHumanMailLive

@Test func aConversationCarriesItsUnsentDraftsAndNotTheirGmailMessages() {
    let account = AccountID(1)
    let date = Date(timeIntervalSince1970: 1_791_795_600)
    let ref = ThreadRef(accountID: account, rowID: ThreadRowID(rawValue: 7), gmailThreadID: GmailThreadID("t7"))
    let dana = EmailAddress(name: "Dana", email: "dana@example.com")
    let me = EmailAddress(email: "me@example.com")
    let thread = ThreadListItem(
        id: ThreadRowID(rawValue: 7), ref: ref, subject: "Plan", snippet: "p", participantsDisplay: "Dana",
        participants: [ParticipantSummary(name: "Dana", email: "dana@example.com", isMe: false, hasUnread: false)],
        messageCount: 1, unreadCount: 0, isUnread: false, draftCount: 1, attachmentCount: 0, isStarred: false,
        isImportant: false, userLabelIDs: [], lastMessageAt: date, sortAt: date,
        snoozedUntil: nil, reminderAt: nil, scheduledSendAt: nil, hasPendingChanges: false)
    func message(_ row: Int64, from: EmailAddress, draft: Bool) -> MessageItem {
        MessageItem(
            id: MessageRowID(rawValue: row), gmailMessageID: GmailMessageID("m\(row)"), date: date, from: from, to: [me],
            cc: [], bcc: [], replyTo: [], subject: "Plan", snippet: "p", labelIDs: [GmailLabelID(draft ? "DRAFT" : "INBOX")],
            isUnread: false, isStarred: false, isDraft: draft, isFromMe: draft, inTrash: false, inSpam: false, references: [],
            hasCalendarInvite: false, bodyState: .stored, attachments: [])
    }
    let content = DraftContent(from: me, to: [dana], cc: [], bcc: [], subject: "Re: Plan", bodyHTML: "<p>Tuesday works.</p>",
                               bodyText: "Tuesday works.", attachments: [])
    func draft(_ id: String, _ state: DraftState) -> DraftListItem {
        DraftListItem(id: DraftID(id), accountID: account, thread: ref, composeMode: .reply,
                      replyToMessageID: GmailMessageID("m1"), content: content, origin: .user, reviewState: .none,
                      state: state, isDirty: false, hasRemoteConflict: false, updatedAt: date)
    }
    let detail = ThreadDetail(thread: thread, messages: [message(1, from: dana, draft: false), message(2, from: me, draft: true)],
                              labels: [], drafts: [draft("d1", .editing), draft("d2", .sent)])

    let conversation = MailStoreAdapter.conversation(detail)
    #expect(conversation.messages.map(\.id.gmailMessageID.rawValue) == ["m1"], "the draft's Gmail message is not a message")
    let shown = conversation.drafts.first
    #expect(conversation.drafts.map(\.id.rawValue) == ["d1"], "a sent draft is gone")
    #expect(shown?.thread == conversation.id && shown?.mode == .reply)
    #expect(shown?.fields.to.map(\.email) == ["dana@example.com"] && shown?.fields.bodyText == "Tuesday works.")
}
