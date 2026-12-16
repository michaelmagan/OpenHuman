import CoreGraphics
import Foundation
import ImageIO
import MailFakes
import MailModel
import MailRender
import OpenHumanCore
import Testing
import UniformTypeIdentifiers
@testable import MailFeatures

@MainActor
@Suite(.serialized) struct OutgoingInlineImagesTests {
    static let own = "<div dir=\"auto\"><p>Here it is</p><p><img src=\"cid:mine@example.test\" alt=\"Mine\"></p></div>"
    static let forwardQuote = "<div class=\"gmail_quote\" data-oh-quote=\"1\"><div class=\"gmail_attr\">---------- "
        + "Forwarded message ---------<br>From: Dana<br></div><div><img src=\"cid:logo@example.test\" alt=\"Logo\">"
        + "<p>Quarterly numbers</p></div></div>"

    func row(_ html: String, attachments: [DraftAttachmentInfo]) -> DraftSummary {
        DraftSummary(id: DraftKey(UUID().uuidString.lowercased()), account: ComposeFixture.work, mode: .forward,
                     fields: DraftFields(to: [EmailAddress(email: "dana@example.com")], subject: "Numbers",
                                         bodyHTML: html, attachments: attachments),
                     updatedAt: Date(timeIntervalSince1970: 1_790_000_000))
    }

    // A picture the draft got from Gmail: no local copy and no source message, only its Content-ID
    static let remotePicture = DraftAttachmentInfo(filename: "mine.png", mimeType: "image/png", size: 2_000,
                                                   contentID: "mine@example.test", isInline: true)

    func expectEveryCidHasOnePart(_ fields: DraftFields, sourceLocation: SourceLocation = #_sourceLocation) {
        for id in InlineParts.referencedContentIDs(inHTML: fields.bodyHTML) {
            let parts = fields.attachments.filter {
                $0.isInline && $0.contentID.map { InlineParts.normalize($0).lowercased() } == id
            }
            #expect(parts.count == 1, "cid:\(id) has \(parts.count) parts", sourceLocation: sourceLocation)
        }
        for part in fields.attachments where part.isInline {
            let id = part.contentID.map { InlineParts.normalize($0).lowercased() } ?? ""
            #expect(InlineParts.referencedContentIDs(inHTML: fields.bodyHTML).contains(id),
                    "inline part \(id) goes out with nothing showing it", sourceLocation: sourceLocation)
        }
    }

    @Test func aGmailSidePictureTheUserDeletedIsNotSent() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        session.load(from: row(Self.own, attachments: [Self.remotePicture]), recovered: nil)
        #expect(session.document.inlineImageIDs == ["mine@example.test"])
        #expect(session.assembledFields().attachments.map(\.contentID) == ["mine@example.test"], "shown, so sent")

        session.updateBody(doc("Here it is"))
        let fields = session.assembledFields()
        #expect(!fields.bodyHTML.contains("cid:"))
        #expect(fields.attachments.isEmpty, "the deleted picture's part stays out of the message")
        #expect(session.outgoingAttachments.isEmpty && session.attachmentBytes == 0)
        #expect(session.attachments.count == 1, "kept in the session, so undo can bring the picture back")
    }

    @Test func aForwardsQuotedPictureStillGoesOutWhileUnshownPartsDoNot() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let report = DraftAttachmentInfo(sourceAttachmentID: 44, filename: "report.pdf", mimeType: "application/pdf",
                                         size: 9_000)
        let logo = DraftAttachmentInfo(sourceAttachmentID: 41, filename: "logo.png", mimeType: "image/png", size: 3_000,
                                       contentID: "logo@example.test", isInline: true)
        let sameLogo = DraftAttachmentInfo(sourceAttachmentID: 42, filename: "logo.png", mimeType: "image/png",
                                           size: 3_000, contentID: "<Logo@Example.test>", isInline: true)
        let unshown = DraftAttachmentInfo(sourceAttachmentID: 43, filename: "spacer.gif", mimeType: "image/gif",
                                          size: 40, contentID: "spacer@example.test", isInline: true)
        session.load(from: row(Self.own + Self.forwardQuote,
                               attachments: [Self.remotePicture, logo, sameLogo, unshown, report]), recovered: nil)
        #expect(session.quotedHTML.contains("cid:logo@example.test"))

        var fields = session.assembledFields()
        #expect(fields.attachments == [Self.remotePicture, logo, report])
        #expect(session.outgoingAttachments == fields.attachments)
        expectEveryCidHasOnePart(fields)

        session.updateBody(doc("Here it is"))
        fields = session.assembledFields()
        #expect(fields.bodyHTML.contains("cid:logo@example.test") && !fields.bodyHTML.contains("cid:mine"))
        #expect(fields.attachments == [logo, report], "the quote's picture still resolves for the recipient")
        #expect(session.outgoingAttachments == fields.attachments)
        #expect(session.attachmentBytes == 12_000)
        expectEveryCidHasOnePart(fields)
    }

    @Test func everyCidInTheSentHTMLResolvesToExactlyOnePart() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let pasted = try #require(session.addInlineImage(data: Data([0x89, 0x50, 0x4E, 0x47]), fileExtension: "png"))
        let kept = DraftAttachmentInfo(filename: "kept.png", mimeType: "image/png", size: 10, contentID: "kept@example.test",
                                       isInline: true)
        session.attachments += [kept, kept, Self.remotePicture]
        let keptRef = InlineImageRef(contentID: "kept@example.test", alt: "Kept")
        let documents: [RichTextDocument] = [
            RichTextDocument(blocks: [.paragraph([.text("Both", [])]), .image(pasted), .image(keptRef)]),
            RichTextDocument(blocks: [.image(keptRef), .paragraph([.text("Twice", [])]), .image(keptRef)]),
            RichTextDocument(blocks: [.quote([.image(pasted)])]),
            doc("None"),
        ]
        for document in documents {
            session.updateBody(document)
            let fields = session.assembledFields()
            expectEveryCidHasOnePart(fields)
            #expect(!fields.attachments.contains { $0.contentID == "mine@example.test" })
        }
    }

    @Test func closingKeepsTheDraftMarkedOpenUntilItsLastWordsAreSaved() async throws {
        let f = ComposeFixture()
        // Every fixture's first draft has the same key, and suites running alongside leave theirs open in `.shared`
        let registry = OpenDraftRegistry()
        f.compose.openDrafts = registry
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        session.to.text = "Dana Ruiz <dana@acme.example>,"
        session.updateBody(doc("First words"))
        await soon { session.draftKey != nil && session.saveState == .saved }
        let key = try #require(session.draftKey)
        #expect(registry.isOpen(key))

        session.updateBody(doc("Final words"))
        f.compose.close(session)
        #expect(registry.isOpen(key), "a scheduled send still waits while the close saves")
        await f.compose.settle()
        #expect(!registry.isOpen(key))
        let row = try #require(await f.draftRow(key))
        #expect(row.fields.bodyHTML.contains("Final words"))
    }

    @Test func aPastedPhotoIsStoredAsAJPEGWithinTheCap() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        let ref = try #require(session.addInlineImage(data: Self.photo(width: 4_000, height: 3_000), fileExtension: "tiff"))
        #expect(ref.alt == "Pasted image")
        let part = try #require(session.attachments.first)
        #expect(part.mimeType == "image/jpeg" && part.filename == "Pasted image.jpg" && part.contentID == ref.contentID)
        #expect(part.size < 3_000_000 && session.notice == nil)
        let file = try #require(session.inlineImageFile(ref.contentID))
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try #require((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue)
        let height = try #require((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue)
        #expect(width == PastedImage.maximumPixelSide && height == PastedImage.maximumPixelSide * 3 / 4)
    }

    // A synthetic photo-like bitmap saved as TIFF, the type a copied photo arrives as: smooth colour gradients with
    // mild deterministic grain at an eighth of the size, scaled up smoothly so neighbouring pixels differ and it
    // compresses about as a photo does (pure noise would not)
    static func photo(width: Int, height: Int) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let (smallWidth, smallHeight) = (width / 8, height / 8)
        let noise = CGContext(data: nil, width: smallWidth, height: smallHeight, bitsPerComponent: 8,
                              bytesPerRow: smallWidth * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let bytes = noise.data!.bindMemory(to: UInt8.self, capacity: smallWidth * smallHeight * 4)
        var seed: UInt32 = 0x9E37_79B9
        for y in 0..<smallHeight {
            for x in 0..<smallWidth {
                let (u, v) = (Double(x) / Double(smallWidth), Double(y) / Double(smallHeight))
                let base = [60 + 150 * v + 30 * sin(7 * u + 3 * v), 80 + 120 * u + 25 * sin(5 * v + 2 * u),
                            210 - 150 * v + 30 * cos(6 * u)]
                for channel in 0..<3 {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let grain = Double(Int(seed >> 24) % 25 - 12)
                    bytes[(y * smallWidth + x) * 4 + channel] = UInt8(max(0, min(255, base[channel] + grain)))
                }
            }
        }
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.interpolationQuality = .high
        context.draw(noise.makeImage()!, in: CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out as CFMutableData, UTType.tiff.identifier as CFString, 1,
                                                           nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        _ = CGImageDestinationFinalize(destination)
        return out as Data
    }
}
