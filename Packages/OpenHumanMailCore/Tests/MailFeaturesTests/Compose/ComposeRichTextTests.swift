import CoreGraphics
import Foundation
import ImageIO
import MailActions
import MailFakes
import MailModel
import MailRender
import OpenHumanCore
import Testing
import UniformTypeIdentifiers
@testable import MailFeatures

@MainActor
final class RecordingFormatter: ComposeFormatEditing {
    var commands: [ComposeFormatCommand] = []
    func applyFormat(_ command: ComposeFormatCommand) { commands.append(command) }
}

@MainActor
@Suite(.serialized) struct ComposeRichTextTests {
    func picture(named name: String) throws -> (file: URL, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("oh-inline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: file)
        return (file, folder)
    }

    // A small synthetic JPEG carrying a GPS location, as a phone photo does
    func phonePhoto(named name: String, in directory: TemporaryDirectory) throws -> URL {
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try #require(context.makeImage())
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 48.8584, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 2.2945, kCGImagePropertyGPSLongitudeRef: "E"]
        let properties: [CFString: Any] = [kCGImagePropertyGPSDictionary: gps]
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out as CFMutableData,
                                                                        UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let file = directory.url.appendingPathComponent(name)
        try (out as Data).write(to: file)
        return file
    }

    @Test func aDroppedPhotoIsSentWithoutItsLocation() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let directory = TemporaryDirectory("oh-phone-photo", isDirectory: true)
        defer { directory.cleanup() }
        let file = try phonePhoto(named: "Beach.jpg", in: directory)
        let original = try Data(contentsOf: file)
        let originalSource = try #require(CGImageSourceCreateWithData(original as CFData, nil))
        let originalProperties = CGImageSourceCopyPropertiesAtIndex(originalSource, 0, nil) as? [CFString: Any]
        #expect(originalProperties?[kCGImagePropertyGPSDictionary] != nil, "the fixture carries a location")

        let ref = try #require(await session.addInlineImage(file: file))
        #expect(ref.alt == "Beach", "the alt text still comes from the dropped file's name")
        let part = try #require(session.attachments.first)
        #expect(part.isInline && part.filename == "Beach.jpg")
        let copy = try #require(session.inlineImageFile(ref.contentID))
        let sent = try Data(contentsOf: copy)
        #expect(sent != original)
        let sentSource = try #require(CGImageSourceCreateWithData(sent as CFData, nil))
        let sentProperties = try #require(CGImageSourceCopyPropertiesAtIndex(sentSource, 0, nil) as? [CFString: Any])
        #expect(sentProperties[kCGImagePropertyGPSDictionary] == nil)
    }

    @Test func aPlainTextForwardListsTheForwardedPicturesItSendsAsFiles() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let file = DraftAttachmentInfo(sourceAttachmentID: 40, filename: "report.pdf", mimeType: "application/pdf", size: 10)
        let logo = DraftAttachmentInfo(sourceAttachmentID: 41, filename: "image001.png", mimeType: "image/png", size: 20,
                                       contentID: "image001.png@01DA0000.00000000", isInline: true)
        let pasted = DraftAttachmentInfo(filename: "Pasted image.png", mimeType: "image/png", size: 30,
                                         contentID: "pasted-1@openhuman", isInline: true)
        session.attachments = [file, logo, pasted]
        #expect(session.fileAttachments == [file], "in rich text a forwarded picture shows in the quote")

        session.setPlainText(true)
        #expect(session.fileAttachments == [file, logo], "plain text sends it as a file, so it is listed as one")
        #expect(session.assembledFields().attachments == [file, logo])
        #expect(session.outgoingAttachments == [file, logo])
        #expect(session.attachmentBytes == 30)

        session.removeAttachment(logo)
        #expect(session.fileAttachments == [file] && session.assembledFields().attachments == [file])
    }

    @Test func aSnippetSavedFromADraftWithAPictureLeavesThePictureOutAndSaysSo() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let source = try picture(named: "Chart.png")
        defer { try? FileManager.default.removeItem(at: source.folder) }
        let ref = try #require(await session.addInlineImage(file: source.file))
        session.subject = "Weekly chart"
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("Numbers below", [])]), .image(ref)]))

        await f.compose.saveAsSnippet(session)
        var saved: [SnippetInfo] = []
        for try await list in f.store.snippets(nil) {
            saved = list
            break
        }
        let snippet = try #require(saved.first { $0.name == "Weekly chart" })
        #expect(snippet.bodyHTML.contains("Numbers below"))
        #expect(!snippet.bodyHTML.contains("cid:") && !snippet.bodyHTML.contains("<img"), "\(snippet.bodyHTML)")
        #expect(f.postedToasts.contains("Saved snippet “Weekly chart” without its pictures"), "\(f.postedToasts)")
        #expect(session.document.inlineImageIDs.count == 1, "the draft keeps its picture")

        session.subject = "Text only"
        session.updateBody(doc("Just words"))
        await f.compose.saveAsSnippet(session)
        #expect(f.postedToasts.contains("Saved snippet “Text only”"), "\(f.postedToasts)")
    }

    @Test func anInlineImageGoesOutWithItsPartOnlyWhileTheTextShowsIt() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let source = try picture(named: "Chart.png")
        defer { try? FileManager.default.removeItem(at: source.folder) }

        let ref = try #require(await session.addInlineImage(file: source.file))
        #expect(ref.alt == "Chart" && ref.contentID.hasSuffix("@openhuman"))
        let part = try #require(session.attachments.first)
        #expect(part.isInline && part.contentID == ref.contentID && part.mimeType == "image/png" && part.size == 8)
        #expect(part.localPath?.hasPrefix("Drafts/") == true, "copied under the drafts directory like a file")
        #expect(session.fileAttachments.isEmpty, "an inline image is no attachment chip")
        #expect(session.hasInlineImage(ref.contentID) && !session.hasInlineImage("other@openhuman"))
        let copy = try #require(session.inlineImageFile(ref.contentID))
        #expect(FileManager.default.fileExists(atPath: copy.path) && copy != source.file)

        session.to.text = "Dana Ruiz <dana@acme.example>,"
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("See the chart", [])]), .image(ref)]))
        let fields = session.assembledFields()
        #expect(fields.bodyHTML.contains("<img src=\"cid:\(ref.contentID)\" alt=\"Chart\""))
        #expect(fields.bodyText?.contains("See the chart\n[image: Chart]") == true, "the text alternative names it")
        #expect(fields.attachments.map(\.contentID) == [ref.contentID] && session.attachmentBytes == 8)
        await soon { session.draftKey != nil && session.saveState == .saved }
        let key = try #require(session.draftKey)
        let row = try #require(await f.draftRow(key))
        #expect(row.fields.attachments.first?.isInline == true && row.fields.bodyHTML.contains("cid:\(ref.contentID)"))

        session.updateBody(doc("See the chart"))
        #expect(session.assembledFields().attachments.isEmpty && session.attachmentBytes == 0)
        #expect(session.attachments.count == 1)
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("See the chart", [])]), .image(ref)]))
        #expect(session.assembledFields().attachments.count == 1)
    }

    @Test func aPictureWithoutItsPartStaysOutOfTheSentHTML() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        session.updateBody(RichTextDocument(blocks: [.paragraph([.text("Hi", [])]),
                                                     .image(InlineImageRef(contentID: "gone@elsewhere", alt: "Logo"))]))
        let fields = session.assembledFields()
        #expect(!fields.bodyHTML.contains("cid:") && !(fields.bodyText ?? "").contains("[image"))
        #expect(fields.bodyHTML.contains("Hi"))
    }

    @Test func pastedImageDataBecomesAnInlineImage() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try #require(session.addInlineImage(data: Data([0x89, 0x50, 0x4E, 0x47]), fileExtension: "png"))
        #expect(ref.alt == "Pasted image")
        let copy = try #require(session.inlineImageFile(ref.contentID))
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(!copy.path.contains("OpenHumanMailPaste-"), "the copy lives with the draft, not in the pasted bytes' folder")
        #expect(session.attachments.first?.mimeType == "image/png" && session.attachments.first?.size == 4)
    }

    @Test func aFileThatCannotBeCopiedSaysSo() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("oh-missing-\(UUID().uuidString).png")
        let ref = await session.addInlineImage(file: missing)
        #expect(ref == nil)
        #expect(session.notice == ComposeSession.Notice(.error, "Couldn't add the image.") && session.attachments.isEmpty)
    }

    @Test func thePaletteTogglesTheFormattingBarRemembersItAndTheButtonsReachTheEditor() async throws {
        let f = ComposeFixture()
        await f.loaded()
        await f.compose.settle()
        let session = try #require(f.compose.openNew(placement: .modal))
        #expect(!f.compose.showsFormatBar)
        let descriptor = try #require(ActionCatalog.descriptor(.toggleFormatBar))
        #expect(descriptor.defaultBindings.map(\.description) == ["⌥⌘F"] && descriptor.shortcutHint == "⌥⌘F")
        #expect(descriptor.appearsInPalette && descriptor.scopes == [.composer] && !descriptor.changesMail)
        #expect(f.env.actions.availability(.toggleFormatBar, host: session) == .enabled)
        #expect(await f.run(.toggleFormatBar, in: session))
        #expect(f.compose.showsFormatBar)
        await f.compose.settle()
        #expect(try await f.store.get(ComposeSettings.showFormatBar) == true, "remembered")
        #expect(await f.run(.toggleFormatBar, in: session))
        await f.compose.settle()
        #expect(!f.compose.showsFormatBar)
        #expect(try await f.store.get(ComposeSettings.showFormatBar) == false)

        let editor = RecordingFormatter()
        session.formatter = editor
        session.applyFormat(.bold)
        session.applyFormat(.numberedList)
        #expect(editor.commands == [.bold, .numberedList])
        session.updateFormatState(ComposeFormatState(marks: [.bold, .italic], list: .numbered, hasSelection: true))
        #expect(session.formatState.isActive(.bold) && session.formatState.isActive(.italic))
        #expect(session.formatState.isActive(.numberedList) && !session.formatState.isActive(.bulletList))
        #expect(!session.formatState.isActive(.underline) && !session.formatState.isActive(.clearFormatting))
        #expect(f.recorder.calls.isEmpty, "formatting saves nothing by itself")
    }

    @Test func theFormattingBarIsALocalSettingThatWritesNoMail() async throws {
        let f = ComposeFixture()
        await f.loaded()
        await f.compose.settle()
        let session = try #require(f.compose.openNew(placement: .modal))
        #expect(f.env.actions.availability(.toggleFormatBar, host: session) == .enabled)
        #expect(await f.run(.toggleFormatBar, in: session))
        #expect(f.compose.showsFormatBar)
        #expect(f.recorder.calls.isEmpty, "a local setting: nothing reaches the mail ports")
    }

    @Test func aPasteThatLeftAnImageOutSaysSoInOneLine() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        session.didPaste(ComposePaste.Report(removedParameters: 3, droppedHidden: 2))
        #expect(session.notice == nil, "removed tracking parameters and hidden text are not worth a word")
        session.didPaste(ComposePaste.Report(droppedImages: 1))
        #expect(session.notice?.kind == .info && session.notice?.text.contains("An image was left out") == true)
        session.didPaste(ComposePaste.Report(removedParameters: 1, droppedImages: 3))
        let text = try #require(session.notice?.text)
        #expect(text.contains("3 images") && !text.contains("link"))
    }

    @Test func aReopenedDraftKeepsTheSignatureChoiceItWasSavedWith() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        await session.settle()
        #expect(session.signature != nil, "the default From has a signature")
        session.to.text = "Dana Ruiz <dana@acme.example>,"
        session.includesSignature = false
        session.updateBody(doc("Without a signature"))
        await soon { session.draftKey != nil && session.saveState == .saved }
        let key = try #require(session.draftKey)
        #expect(!(try #require(await f.draftRow(key))).fields.bodyHTML.contains("gmail_signature"))
        f.compose.close(session)
        await f.compose.settle()

        f.compose.recovery.remove(key)
        let reopened = try #require(await f.compose.openDraft(key).value)
        #expect(!reopened.includesSignature)
        #expect(!reopened.assembledFields().bodyHTML.contains("gmail_signature"), "no signature grows back on save")
        f.compose.close(reopened)
        await f.compose.settle()

        let second = try #require(f.compose.openNew(placement: .modal))
        await second.settle()
        second.to.text = "Dana Ruiz <dana@acme.example>,"
        second.updateBody(doc("With a signature"))
        await soon { second.draftKey != nil && second.saveState == .saved }
        let secondKey = try #require(second.draftKey)
        f.compose.close(second)
        await f.compose.settle()
        f.compose.recovery.remove(secondKey)
        let again = try #require(await f.compose.openDraft(secondKey).value)
        #expect(again.includesSignature && again.assembledFields().bodyHTML.contains("gmail_signature"))
    }

    @Test func theQuotesTextComesFromItsHTMLWhenTheStoredTextLacksIt() {
        let quote = "<div class=\"gmail_quote\" data-oh-quote=\"1\"><div dir=\"ltr\" class=\"gmail_attr\">On Oct 1, Dana "
            + "&lt;dana@acme.example&gt; wrote:<br></div><blockquote>Hi<br>there</blockquote></div>"
        for text in [nil, "Thanks", "Something else entirely"] as [String?] {
            let split = QuoteSplit.splitText(text, quoteHTML: quote, ownText: "Thanks")
            #expect(split.hasPrefix("On Oct 1, Dana <dana@acme.example> wrote:"), "\(String(describing: text)): \(split)")
            #expect(split.contains("> Hi") && split.contains("> there"))
        }
        #expect(QuoteSplit.splitText(nil, quoteHTML: "", ownText: "Thanks") == "", "no quote, no quote text")
        let forward = "<div class=\"gmail_quote\" data-oh-quote=\"1\"><div class=\"gmail_attr\">---------- Forwarded message "
            + "---------<br>From: Dana<br></div><div>Body</div></div>"
        let forwarded = QuoteSplit.text(fromQuoteHTML: forward)
        #expect(forwarded.hasPrefix("---------- Forwarded message") && !forwarded.contains("> "))
    }
}
