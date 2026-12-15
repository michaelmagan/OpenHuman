import Foundation
import MailFeatures
import MailModel
import MailRender
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PhoneReaderTests {
    @Test func theDocumentGetsItsPhoneStylesAfterTheMessagesOwn() {
        let html = "<html><head><style>p{}</style></head><body>x</body></html>"
        let out = PhoneReaderWebKit.document(html, textScale: 120)
        #expect(out.contains("-webkit-text-size-adjust:120%"))
        let own = out.range(of: "<style>p{}</style>")
        let phone = out.range(of: "text-size-adjust")
        #expect(own != nil && phone != nil)
        #expect(own!.lowerBound < phone!.lowerBound)
        #expect(PhoneReaderWebKit.document("<p>x</p>", textScale: 100).hasPrefix("<meta"))
    }

    @Test func theRuleListsAreValidJSON() throws {
        for rules in [PhoneReaderWebKit.blockAllRemoteRules, PhoneReaderWebKit.imagesOnlyRules] {
            let parsed = try JSONSerialization.jsonObject(with: Data(rules.utf8))
            #expect((parsed as? [Any])?.isEmpty == false)
        }
    }

    @Test func theQuoteScriptOpensAndClosesEveryFold() {
        #expect(PhoneReaderWebKit.quotesScript(open: true).contains("open=true"))
        #expect(PhoneReaderWebKit.quotesScript(open: false).contains("open=false"))
    }

    @Test func inlineImagesAreFoundByContentID() {
        let logo = AttachmentInfo(id: 1, filename: "logo.png", mimeType: "image/png", size: 10,
                                  contentID: "<logo@mail>", isInline: true)
        let file = AttachmentInfo(id: 2, filename: "a.pdf", mimeType: "application/pdf", size: 10, contentID: nil,
                                  isInline: false)
        let source = InlineImageSource(attachments: [logo, file]) { _ in throw CancellationError() }
        #expect(source.attachment(forContentID: "logo@mail")?.id == 1)
        #expect(source.attachment(forContentID: "LOGO@MAIL")?.id == 1)
        #expect(source.attachment(forContentID: "other") == nil)
    }

    @Test func inlineImageTypesComeFromTheBytes() {
        #expect(PhoneInlinePartHandler.imageType(of: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0])) == "image/png")
        #expect(PhoneInlinePartHandler.imageType(of: Data([0xFF, 0xD8, 0xFF, 0xE0])) == "image/jpeg")
        #expect(PhoneInlinePartHandler.imageType(of: Data("<svg/>".utf8)) == nil)
    }

    @Test func aConversationBecomesAPDF() {
        let document = ConversationPrintDocument(title: "Plans", html: "<html><body><p>Hello</p></body></html>")
        let data = ConversationOutput.pdf(from: document)
        #expect(String(decoding: data.prefix(4), as: UTF8.self) == "%PDF")
    }

    @Test func everyRiskHasPhoneWording() {
        for name in ["a.app", "a.pkg", "a.dmg", "a.mobileconfig", "a.webloc"] {
            let risk = AttachmentRisk.of(filename: name)
            #expect(risk != nil)
            if let risk { #expect(!AttachmentPreviewSheet.riskText(risk).contains("Mac")) }
        }
        #expect(AttachmentRisk.of(filename: "photo.jpg") == nil)
    }
}
