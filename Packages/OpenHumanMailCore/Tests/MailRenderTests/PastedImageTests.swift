import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MailRender

// Synthetic bitmaps drawn here: a photo-like picture of soft colour with grain, and a text-like screenshot of flat colours
enum SyntheticBitmap {
    // Smooth colour gradients with mild deterministic grain at an eighth of the size, scaled up smoothly: every pixel
    // differs from its neighbours and the picture compresses about as a photo does (pure noise would not).
    // `alphaChannel` saves it with an alpha channel; `transparentCorner` also clears a corner
    static func photo(width: Int, height: Int, type: UTType, alphaChannel: Bool = false,
                      transparentCorner: Bool = false) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let (smallWidth, smallHeight) = (max(width / 8, 1), max(height / 8, 1))
        let noise = CGContext(data: nil, width: smallWidth, height: smallHeight, bitsPerComponent: 8,
                              bytesPerRow: smallWidth * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let bytes = noise.data!.bindMemory(to: UInt8.self, capacity: smallWidth * smallHeight * 4)
        photoPixels(bytes, width: smallWidth, height: smallHeight, seed: 0x2545_F491)
        let info = alphaChannel || transparentCorner ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: info.rawValue)!
        context.interpolationQuality = .high
        context.draw(noise.makeImage()!, in: CGRect(x: 0, y: 0, width: width, height: height))
        if transparentCorner { context.clear(CGRect(x: 0, y: 0, width: width / 5, height: height / 5)) }
        return encode(context.makeImage()!, type: type)
    }

    // Soft gradients and gentle waves of colour, plus grain of up to 12 levels per channel
    static func photoPixels(_ bytes: UnsafeMutablePointer<UInt8>, width: Int, height: Int, seed start: UInt32) {
        var seed = start
        for y in 0..<height {
            for x in 0..<width {
                let (u, v) = (Double(x) / Double(width), Double(y) / Double(height))
                let base = [60 + 150 * v + 30 * sin(7 * u + 3 * v), 80 + 120 * u + 25 * sin(5 * v + 2 * u),
                            210 - 150 * v + 30 * cos(6 * u)]
                for channel in 0..<3 {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let grain = Double(Int(seed >> 24) % 25 - 12)
                    bytes[(y * width + x) * 4 + channel] = UInt8(max(0, min(255, base[channel] + grain)))
                }
            }
        }
    }

    // White page, a coloured title bar and rows of dark "words": a few exact colours in large flat areas
    static func screenshot(width: Int, height: Int, type: UTType) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: height - 60, width: width, height: 60))
        context.setFillColor(CGColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1))
        var line = 0
        for y in stride(from: height - 100, to: 40, by: -24) {
            var x = 40
            var word = line
            while x < width - 80 {
                let length = 20 + (word * 37) % 70
                context.fill(CGRect(x: x, y: y, width: length, height: 12))
                x += length + 10
                word += 1
            }
            line += 1
        }
        return encode(context.makeImage()!, type: type)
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
        let tiff = SyntheticBitmap.photo(width: 4_000, height: 3_000, type: .tiff)
        let prepared = PastedImage.prepared(tiff, fileExtension: "tiff")
        #expect(prepared.fileExtension == "jpg")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.type == UTType.jpeg.identifier)
        #expect(max(info.width, info.height) == PastedImage.maximumPixelSide)
        #expect(info.width * 3 == info.height * 4, "aspect ratio kept")
        #expect(prepared.data.count < 3_000_000)
    }

    @Test func anOpaquePhotoSavedWithAnAlphaChannelIsStillAPhoto() throws {
        let png = SyntheticBitmap.photo(width: 1_600, height: 1_200, type: .png, alphaChannel: true)
        let prepared = PastedImage.prepared(png, fileExtension: "png")
        #expect(prepared.fileExtension == "jpg")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.type == UTType.jpeg.identifier && info.width == 1_600 && info.height == 1_200)
    }

    @Test func aLargeTextLikeScreenshotStaysPNG() throws {
        let tiff = SyntheticBitmap.screenshot(width: 2_000, height: 1_500, type: .tiff)
        let prepared = PastedImage.prepared(tiff, fileExtension: "tiff")
        #expect(prepared.fileExtension == "png", "JPEG would blur its text")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.type == UTType.png.identifier && info.width == 2_000 && info.height == 1_500)

        let png = SyntheticBitmap.screenshot(width: 2_000, height: 1_500, type: .png)
        #expect(PastedImage.prepared(png, fileExtension: "png").fileExtension == "png")
    }

    @Test func aScreenshotOverTheCapIsScaledButStaysPNG() throws {
        let png = SyntheticBitmap.screenshot(width: 4_000, height: 2_000, type: .png)
        let prepared = PastedImage.prepared(png, fileExtension: "png")
        #expect(prepared.fileExtension == "png")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.type == UTType.png.identifier)
        #expect(info.width == PastedImage.maximumPixelSide && info.height == PastedImage.maximumPixelSide / 2)
    }

    @Test func aPictureWithTransparencyStaysPNGAndIsOnlyScaled() throws {
        let png = SyntheticBitmap.photo(width: 3_200, height: 1_600, type: .png, transparentCorner: true)
        let prepared = PastedImage.prepared(png, fileExtension: "png")
        #expect(prepared.fileExtension == "png")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.type == UTType.png.identifier && info.hasAlpha)
        #expect(info.width == PastedImage.maximumPixelSide && info.height == PastedImage.maximumPixelSide / 2)
    }

    @Test func aSmallScreenshotKeepsItsBytes() {
        let png = SyntheticBitmap.screenshot(width: 800, height: 600, type: .png)
        #expect(PastedImage.prepared(png, fileExtension: "png") == .init(data: png, fileExtension: "png"))
    }

    @Test func aJPEGWithinTheCapKeepsItsBytes() {
        let jpeg = SyntheticBitmap.photo(width: 2_000, height: 1_500, type: .jpeg)
        #expect(PastedImage.prepared(jpeg, fileExtension: "jpg") == .init(data: jpeg, fileExtension: "jpg"))
    }

    @Test func bytesThatAreNoPictureOrMoveAreLeftAlone() {
        let junk = Data([0x89, 0x50, 0x4E, 0x47])
        #expect(PastedImage.prepared(junk, fileExtension: "png") == .init(data: junk, fileExtension: "png"))
        let gif = SyntheticBitmap.screenshot(width: 1_600, height: 1_200, type: .gif)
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
