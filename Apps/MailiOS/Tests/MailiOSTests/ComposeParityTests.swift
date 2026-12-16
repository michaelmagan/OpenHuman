import Foundation
import MailFakes
import MailFeatures
import MailModel
import MailRender
import OpenHumanCore
import Testing
import UIKit
@testable import OpenHumanMail

extension ComposeSheet {
    /// A body of plain paragraphs, one per line, for tests that only need some text in a session.
    static func document(_ text: String) -> RichTextDocument {
        RichTextDocument(blocks: text.components(separatedBy: "\n").map { .paragraph($0.isEmpty ? [] : [.text($0, [])]) })
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ComposeParityTests {
    private func open() async throws -> (PhoneMail, ComposeSession) {
        let phone = await loadedPhone()
        phone.newMessage()
        let session = try #require(phone.composer)
        return (phone, session)
    }

    private func staged(_ phone: PhoneMail) -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("oh-compose-\(UUID().uuidString)")
        phone.compose.staging = DirectoryAttachmentStaging(directory: directory)
        return directory
    }

    @Test func bccRowsHoldAddressesAndGoIntoTheDraft() async throws {
        let (_, session) = try await open()
        session.showBcc()
        session.bcc.text = "hidden@example.test"
        #expect(session.bcc.commitText())
        #expect(session.bcc.tokens.map(\.email) == ["hidden@example.test"])
        #expect(session.assembledFields().bcc.map(\.email) == ["hidden@example.test"])
        #expect(ComposeSendFlow.canSend(session))
    }

    @Test func sendNeedsARecipientOrTextToBecomeOne() async throws {
        let (_, session) = try await open()
        #expect(!ComposeSendFlow.canSend(session))
        session.cc.text = "someone@example.test"
        #expect(ComposeSendFlow.canSend(session))
    }

    @Test func choosingFromChangesTheSendingAddress() async throws {
        let (_, session) = try await open()
        guard let other = session.fromChoices.first(where: { $0 != session.from }) else {
            #expect(!session.offersFromPicker)
            return
        }
        #expect(session.offersFromPicker)
        session.chooseFrom(other)
        #expect(session.from == other)
        #expect(session.assembledFields().from?.email == other.email)
    }

    @Test func theSignatureCanBeLeftOutOfOneMessage() async throws {
        let (_, session) = try await open()
        session.includesSignature = false
        #expect(session.signature == nil)
    }

    @Test func attachingAFileAddsAChipAndRemovingIt() async throws {
        let (phone, session) = try await open()
        let directory = staged(phone)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: file)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: directory)
        }
        session.attach([file])
        #expect(session.fileAttachments.count == 1)
        #expect(session.fileAttachments.first?.size == 5)
        #expect(session.assembledFields().attachments.count == 1)
        let attachment = try #require(session.fileAttachments.first)
        session.removeAttachment(attachment)
        #expect(session.fileAttachments.isEmpty)
    }

    @Test func aPictureInTheBodyIsSentInlineWithItsContentID() async throws {
        let (phone, session) = try await open()
        let directory = staged(phone)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = try #require(PhotoImport.encode(PhotoImport.scaled(UIImageFactory.square(40), maxLongEdge: 2048),
                                                  preferringPNG: true))
        let ref = try #require(session.addInlineImage(data: png.data, fileExtension: png.fileExtension))
        #expect(session.hasInlineImage(ref.contentID))
        #expect(session.fileAttachments.isEmpty, "an inline picture is not an attachment chip")
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("see", [])]), .image(ref.sized(CGSize(width: 40, height: 40)))]))
        let fields = session.assembledFields()
        #expect(fields.bodyHTML.contains("cid:\(ref.contentID)"))
        #expect(fields.attachments.contains { $0.isInline && $0.contentID == ref.contentID })
        #expect(session.inlineImageFile(ref.contentID) != nil)
    }

    @Test func aPictureRemovedFromTheBodyIsNotSent() async throws {
        let (phone, session) = try await open()
        let directory = staged(phone)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = try #require(PhotoImport.encode(UIImageFactory.square(40), preferringPNG: true))
        let ref = try #require(session.addInlineImage(data: png.data, fileExtension: png.fileExtension))
        session.updateBody(RichTextDocument(blocks: [.image(ref)]))
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("never mind", [])])]))
        #expect(!session.assembledFields().attachments.contains { $0.contentID == ref.contentID })
    }

    @Test func sendLaterAsksForTheTimePickerOverTheComposer() async throws {
        let (phone, session) = try await open()
        session.to.text = "dana@example.test"
        _ = session.to.commitText()
        #expect(ComposeSendFlow.pickSendTime(phone, session))
        guard case .time(let model) = phone.environment.overlays.overlay else { Issue.record("no time overlay"); return }
        #expect(PhoneTimePurpose(model.kind) == .sendLater)
    }

    @Test func aReminderRequestShowsThePickerOnlyWhenTheManagerOpenedOne() async throws {
        let (phone, session) = try await open()
        let opened = ComposeSendFlow.pickReminder(phone, session)
        if opened {
            guard case .time(let model) = phone.environment.overlays.overlay else { Issue.record("no time overlay"); return }
            #expect(PhoneTimePurpose(model.kind) == .remind)
        } else {
            if case .time = phone.environment.overlays.overlay { Issue.record("a time overlay without the manager opening one") }
        }
    }

    @Test func sendingQueuesAMessageThatOffersUndo() async throws {
        let (phone, session) = try await open()
        session.to.text = "dana@example.test"
        _ = session.to.commitText()
        session.subject = "Lunch"
        session.updateBody(ComposeSheet.document("See you there."))
        phone.send(session)
        await untilObserved { !phone.compose.sending.isEmpty }
        let message = try #require(phone.compose.sending.first)
        #expect(message.subject == "Lunch")
        #expect(message.to.map(\.email) == ["dana@example.test"])
        #expect(message.offersUndo || message.state == .sending || message.state == .sent)
        #expect(phone.composer == nil, "the composer is gone and the sending card carries on")
    }

    @Test func closingKeepsADraftThatReopensWithItsText() async throws {
        let (phone, session) = try await open()
        session.subject = "Plan"
        session.updateBody(ComposeSheet.document("Draft text"))
        phone.closeComposer(session)
        await phone.compose.settle()
        let key = try #require(session.draftKey)
        let reopened = try #require(await phone.compose.openDraft(key).value)
        #expect(reopened.subject == "Plan")
        #expect(reopened.plainText == "Draft text")
    }

    @Test func linkAddressesAreCheckedAndGivenAScheme() {
        #expect(ComposeLink.url(from: "example.com/path")?.absoluteString == "https://example.com/path")
        #expect(ComposeLink.url(from: " https://example.com ")?.absoluteString == "https://example.com")
        #expect(ComposeLink.url(from: "mailto:a@example.com")?.scheme == "mailto")
        #expect(ComposeLink.url(from: "javascript:alert(1)") == nil)
        #expect(ComposeLink.url(from: "two words") == nil)
        #expect(ComposeLink.url(from: "") == nil)
    }

    @Test func suggestionsMergeHistoryWithContactsWithoutRepeats() {
        let history = [EmailAddress(name: "Dana", email: "dana@example.test")]
        let contacts = [EmailAddress(name: "Dana D", email: "Dana@Example.test"), EmailAddress(name: "Eli", email: "eli@example.test"),
                        EmailAddress(name: "Fay", email: "fay@example.test")]
        let merged = RecipientSuggestions.merge(history: history, contacts: contacts, limit: 3)
        #expect(merged.map(\.email) == ["dana@example.test", "eli@example.test", "fay@example.test"])
        let without = RecipientSuggestions.merge(history: history, contacts: contacts, limit: 3, excluding: history)
        #expect(without.map(\.email) == ["eli@example.test", "fay@example.test"])
    }

    @Test func theAttachmentSummaryNamesTheCountAndFlagsTheLimit() {
        #expect(ComposeFooter.summary(count: 1, bytes: 2048).hasPrefix("1 attachment"))
        #expect(ComposeFooter.summary(count: 2, bytes: 2048).hasPrefix("2 attachments"))
        #expect(ComposeFooter.summary(count: 2, bytes: AttachmentLimits.maxTotalBytes + 1).contains("25 MB"))
    }

    @Test func attachmentIconsFollowTheFileType() {
        #expect(ComposeFooter.symbol(filename: "a.png", mimeType: "image/png") == "photo")
        #expect(ComposeFooter.symbol(filename: "a.pdf", mimeType: "application/pdf") == "doc.richtext")
        #expect(ComposeFooter.symbol(filename: "a.unknownext", mimeType: "application/octet-stream") == "doc")
    }
}

private enum UIImageFactory {
    static func square(_ side: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }
}
