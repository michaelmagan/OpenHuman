import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MailRender

// Synthetic bitmaps drawn here: two flat colours and a band, opaque or with a transparent corner
enum SyntheticBitmap {
    static func data(width: Int, height: Int, alpha: Bool, type: UTType) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: info.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 3))
        if alpha { context.clear(CGRect(x: 0, y: 0, width: width / 5, height: height / 5)) }
        return encode(context.makeImage()!, type: type)
    }

    // An opaque picture saved with an alpha channel, the way a bitmap turned into PNG often is
    static func opaqueWithAlphaChannel(width: Int, height: Int) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.3, green: 0.7, blue: 0.4, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return encode(context.makeImage()!, type: .png)
    }

    static func encode(_ image: CGImage, type: UTType) -> Data {
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out as CFMutableData, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        _ = CGImageDestinationFinalize(destination)
        return out as Data
    }

    static func info(_ data: Data) -> (type: String, width: Int, height: Int, hasAlpha: Bool)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        return (type, width, height, (properties[kCGImagePropertyHasAlpha] as? Bool) ?? false)
    }
}

struct PastedImageTests {
    @Test func theCapIsTwiceTheLargestPictureOr3000PixelsWhicheverIsSmaller() {
        #expect(PastedImage.maximumPixelSide == min(2 * Int(InlineImageSizing.maximumSide), 3_000))
    }

    @Test func aLargeOpaquePhotoBecomesAJPEGNoLargerThanTheCap() throws {
        let tiff = SyntheticBitmap.data(width: 4_000, height: 3_000, alpha: false, type: .tiff)
        let prepared = PastedImage.prepared(tiff, fileExtension: "tiff")
        #expect(prepared.fileExtension == "jpg")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.type == UTType.jpeg.identifier)
        #expect(max(info.width, info.height) == PastedImage.maximumPixelSide)
        #expect(info.width * 3 == info.height * 4, "aspect ratio kept")
        #expect(prepared.data.count < 3_000_000)
    }

    @Test func anOpaquePictureSavedWithAnAlphaChannelIsStillAPhoto() throws {
        let png = SyntheticBitmap.opaqueWithAlphaChannel(width: 1_600, height: 1_200)
        let prepared = PastedImage.prepared(png, fileExtension: "png")
        #expect(prepared.fileExtension == "jpg")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.type == UTType.jpeg.identifier && info.width == 1_600 && info.height == 1_200)
    }

    @Test func aPictureWithTransparencyStaysPNGAndIsOnlyScaled() throws {
        let png = SyntheticBitmap.data(width: 4_000, height: 2_000, alpha: true, type: .png)
        let prepared = PastedImage.prepared(png, fileExtension: "png")
        #expect(prepared.fileExtension == "png")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.type == UTType.png.identifier && info.hasAlpha)
        #expect(info.width == PastedImage.maximumPixelSide && info.height == PastedImage.maximumPixelSide / 2)
    }

    @Test func aSmallScreenshotKeepsItsBytes() {
        let png = SyntheticBitmap.data(width: 800, height: 600, alpha: false, type: .png)
        #expect(PastedImage.prepared(png, fileExtension: "png") == .init(data: png, fileExtension: "png"))
    }

    @Test func aJPEGWithinTheCapKeepsItsBytes() {
        let jpeg = SyntheticBitmap.data(width: 2_000, height: 1_500, alpha: false, type: .jpeg)
        #expect(PastedImage.prepared(jpeg, fileExtension: "jpg") == .init(data: jpeg, fileExtension: "jpg"))
    }

    @Test func bytesThatAreNoPictureOrMoveAreLeftAlone() {
        let junk = Data([0x89, 0x50, 0x4E, 0x47])
        #expect(PastedImage.prepared(junk, fileExtension: "png") == .init(data: junk, fileExtension: "png"))
        let gif = SyntheticBitmap.data(width: 1_600, height: 1_200, alpha: false, type: .gif)
        #expect(PastedImage.prepared(gif, fileExtension: "gif") == .init(data: gif, fileExtension: "gif"))
    }
}

struct ReferencedContentIDTests {
    @Test func everyCidURLIsFoundNormalizedAndDecoded() {
        let html = """
        <p><img src="cid:Chart@Example.test" alt="c"></p><img src='cid:inline%40x'><img src=cid:bare>
        <img src="https://remote.example/x.png"><img src="CID:Upper@x"><img src="cid:a&amp;b">
        """
        #expect(InlineParts.referencedContentIDs(inHTML: html) == ["chart@example.test", "inline@x", "bare", "upper@x", "a&b"])
        #expect(InlineParts.referencedContentIDs(inHTML: "<p>No pictures</p>").isEmpty)
        #expect(InlineParts.referencedContentIDs(inHTML: "cid:").isEmpty)
    }
}
