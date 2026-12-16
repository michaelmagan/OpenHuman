import Foundation
import OpenHumanCore
import OpenHumanMIME
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct DraftMessageTests {
    private static let date = Date(timeIntervalSince1970: 1_790_000_000)

    private func account(displayName: String? = "Ann Example", sendAs: [SendAsIdentity]) -> AccountItem {
        AccountItem(id: AccountID(1), email: "ann@example.com", displayName: displayName, position: 0, status: .active,
                    sendAs: sendAs)
    }

    private func draft(from: String?, subject: String = "Hello", to: [EmailAddress] = [EmailAddress(email: "bo@example.org")],
                       attachments: [DraftAttachment] = []) -> DraftListItem {
        DraftListItem(
            id: DraftID("00000000-0000-4000-8000-000000000001"), accountID: AccountID(1), composeMode: .new,
            content: DraftContent(from: from.map { EmailAddress(email: $0) }, to: to, cc: [], bcc: [], subject: subject,
                                  bodyHTML: "", bodyText: "Hi", attachments: attachments),
            origin: .user, reviewState: .none, state: .editing, isDirty: true, hasRemoteConflict: false,
            updatedAt: Self.date)
    }

    private func build(_ item: DraftListItem, _ account: AccountItem?) async throws -> (OutgoingMessage, ParsedMessage) {
        let message = try await DraftMessage.make(item, account: account, date: Self.date, attachmentData: { _ in Data("x".utf8) })
        return (message.outgoing, try MIMEParser.parse(rfc822: try message.raw(forSend: true)))
    }

    @Test func anAliasWithAReplyToAddressSendsWithReplyTo() async throws {
        let ann = account(sendAs: [
            SendAsIdentity(email: "ann@example.com", name: "Ann Example", isDefault: true, isPrimary: true),
            SendAsIdentity(email: "support@example.com", name: "Support", isDefault: false, isPrimary: false,
                           replyTo: "Team <team@example.com>"),
        ])
        let (outgoing, parsed) = try await build(draft(from: "support@example.com"), ann)
        #expect(outgoing.replyTo == [EmailAddress(name: "Team", email: "team@example.com")])
        #expect(parsed.replyTo.map(\.email) == ["team@example.com"])
        #expect(parsed.from == EmailAddress(name: "Support", email: "support@example.com"))

        let (primary, primaryParsed) = try await build(draft(from: "ann@example.com"), ann)
        #expect(primary.replyTo.isEmpty, "the primary address has no Reply-To set")
        #expect(primaryParsed.replyTo.isEmpty)
    }

    @Test func aReplyToThatIsEmptyTheSenderOrUnusableIsLeftOut() async throws {
        for value in ["", "   ", "support@example.com", "SUPPORT@example.com", "not an address", "a@b>, <evil@x"] {
            let ann = account(sendAs: [SendAsIdentity(email: "support@example.com", name: "Support", isDefault: true,
                                                      isPrimary: false, replyTo: value)])
            let (outgoing, _) = try await build(draft(from: "support@example.com"), ann)
            #expect(outgoing.replyTo.isEmpty, "\(value)")
        }
    }

    @Test func anAliasWithAnEmptyNameSendsWithTheAccountName() async throws {
        let noPrimaryName = account(displayName: "Ann", sendAs: [
            SendAsIdentity(email: "ann@example.com", name: "", isDefault: true, isPrimary: true),
            SendAsIdentity(email: "alias@example.net", name: "", isDefault: false, isPrimary: false),
        ])
        #expect(try await build(draft(from: "alias@example.net"), noPrimaryName).1.from
            == EmailAddress(name: "Ann", email: "alias@example.net"))
        #expect(try await build(draft(from: "ann@example.com"), noPrimaryName).1.from
            == EmailAddress(name: "Ann", email: "ann@example.com"))

        let primaryNamed = account(displayName: "Ann", sendAs: [
            SendAsIdentity(email: "ann@example.com", name: "Ann Example", isDefault: true, isPrimary: true),
            SendAsIdentity(email: "alias@example.net", name: " ", isDefault: false, isPrimary: false),
        ])
        #expect(DraftMessage.sender(draft(from: "alias@example.net"), account: primaryNamed)
            == EmailAddress(name: "Ann Example", email: "alias@example.net"))
        #expect(DraftMessage.sender(draft(from: "stranger@example.org"), account: primaryNamed)
            == EmailAddress(name: nil, email: "stranger@example.org"), "an address that is not ours gets no name")

        let unnamed = account(displayName: nil, sendAs: [SendAsIdentity(email: "ann@example.com", name: "", isDefault: true,
                                                                        isPrimary: true)])
        #expect(DraftMessage.sender(draft(from: nil), account: unnamed) == EmailAddress(name: nil, email: "ann@example.com"))
    }

    @Test func controlCharactersCopiedFromAnIncomingMessageStillSend() async throws {
        let attachment = DraftAttachment(localPath: "Drafts/x/a", filename: "a\tb.pdf", mimeType: "application/pdf", size: 1,
                                         isInline: false)
        let item = draft(from: "ann@example.com", subject: "Re: line\u{0B}break\r\n",
                         to: [EmailAddress(name: "A\u{0B}B", email: "ab@example.org")], attachments: [attachment])
        let (outgoing, parsed) = try await build(item, account(sendAs: []))
        #expect(outgoing.subject == "Re: line break")
        #expect(parsed.subject == "Re: line break")
        #expect(parsed.to == [EmailAddress(name: "A B", email: "ab@example.org")])
        #expect(parsed.attachments.map(\.filename) == ["a b.pdf"])
    }
}
