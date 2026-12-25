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

    static var phoneGPS: [CFString: Any] { [
        kCGImagePropertyGPSLatitude: 48.8584, kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 2.2945, kCGImagePropertyGPSLongitudeRef: "E",
    ] }

    // Re-saves a synthetic picture with the location, camera and rotation a phone writes
    static func withPhoneMetadata(_ data: Data, type: UTType, orientation: Int = 6) throws -> Data {
        let tiff: [CFString: Any] = [kCGImagePropertyTIFFMake: "Synthetic", kCGImagePropertyTIFFModel: "Camera 1"]
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: phoneGPS, kCGImagePropertyTIFFDictionary: tiff,
            kCGImagePropertyOrientation: orientation,
        ]
        return try resaved(data, type: type, properties: properties)
    }

    static func resaved(_ data: Data, type: UTType, properties: [CFString: Any]) throws -> Data {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out as CFMutableData, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    static func dpi(_ properties: [CFString: Any]) -> (width: Double, height: Double) {
        let width = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72
        let height = (properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue ?? 72
        return (width, height)
    }

    static func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    @Test func aPhoneJPEGLosesItsLocationAndCameraDataAndIsTurnedUpright() throws {
        let plain = SyntheticBitmap.photo(width: 1_200, height: 800, type: .jpeg)
        let phone = try Self.withPhoneMetadata(plain, type: .jpeg)
        let before = try Self.properties(phone)
        #expect(before[kCGImagePropertyGPSDictionary] != nil, "the fixture carries a location")
        #expect(PastedImage.carriesPersonalMetadata(before))

        let prepared = PastedImage.prepared(phone, fileExtension: "jpg")
        #expect(prepared.fileExtension == "jpg", "a JPEG stays a JPEG")
        let after = try Self.properties(prepared.data)
        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        let orientation = (after[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        #expect(orientation == 1)
        let tiff = after[kCGImagePropertyTIFFDictionary] as? [String: Any] ?? [:]
        #expect(tiff[kCGImagePropertyTIFFMake as String] == nil && tiff[kCGImagePropertyTIFFModel as String] == nil)
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.width == 800 && info.height == 1_200, "the rotation is applied to the pixels")
        #expect(PastedImage.prepared(prepared.data, fileExtension: "jpg") == prepared, "preparing again keeps the bytes")
    }

    @Test func aSmallPNGWithALocationIsResavedAsPNGWithoutIt() throws {
        let png = try Self.withPhoneMetadata(SyntheticBitmap.screenshot(width: 400, height: 300, type: .png), type: .png,
                                             orientation: 1)
        let prepared = PastedImage.prepared(png, fileExtension: "png")
        #expect(prepared.fileExtension == "png")
        let after = try Self.properties(prepared.data)
        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.width == 400 && info.height == 300)
    }

    @Test func aPictureWithoutPersonalMetadataIsNotFlagged() throws {
        let jpeg = try Self.properties(SyntheticBitmap.photo(width: 600, height: 400, type: .jpeg))
        #expect(!PastedImage.carriesPersonalMetadata(jpeg))
        let png = try Self.properties(SyntheticBitmap.screenshot(width: 600, height: 400, type: .png))
        #expect(!PastedImage.carriesPersonalMetadata(png))
    }

    // A retina screenshot is 144 DPI; without it the composer would show and send it at twice its size
    @Test func aRetinaPNGResavedForItsLocationKeepsItsDPI() throws {
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: Self.phoneGPS, kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144,
        ]
        let png = try Self.resaved(SyntheticBitmap.screenshot(width: 400, height: 300, type: .png), type: .png,
                                   properties: properties)
        let prepared = PastedImage.prepared(png, fileExtension: "png")
        #expect(prepared.data != png, "the location forces a re-save")
        let after = try Self.properties(prepared.data)
        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        let dpi = Self.dpi(after)
        #expect(abs(dpi.width - 144) < 1 && abs(dpi.height - 144) < 1, "DPI: \(dpi)")
    }

    @Test func aRetinaJPEGResavedForItsLocationKeepsItsDPI() throws {
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: Self.phoneGPS, kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144,
        ]
        let jpeg = try Self.resaved(SyntheticBitmap.photo(width: 600, height: 400, type: .jpeg), type: .jpeg,
                                    properties: properties)
        let prepared = PastedImage.prepared(jpeg, fileExtension: "jpg")
        #expect(prepared.fileExtension == "jpg")
        let dpi = Self.dpi(try Self.properties(prepared.data))
        #expect(abs(dpi.width - 144) < 1 && abs(dpi.height - 144) < 1, "DPI: \(dpi)")
    }

    // Scaling keeps the picture's size in points
    @Test func aScaledRetinaPictureKeepsItsSizeInPoints() throws {
        let width = PastedImage.maximumPixelSide * 3 / 2
        let properties: [CFString: Any] = [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144]
        let png = try Self.resaved(SyntheticBitmap.screenshot(width: width, height: 800, type: .png), type: .png,
                                   properties: properties)
        let prepared = PastedImage.prepared(png, fileExtension: "png")
        let info = try #require(SyntheticBitmap.info(prepared.data))
        #expect(info.width == PastedImage.maximumPixelSide)
        let dpi = Self.dpi(try Self.properties(prepared.data))
        let points = Double(info.width) / dpi.width * 72
        #expect(abs(points - Double(width) / 2) < 2, "points: \(points), DPI: \(dpi)")
    }

    // macOS writes "Screenshot" as the EXIF user comment; that and other harmless fields keep the bytes as they are
    @Test func aScreenshotWithOnlyHarmlessMetadataKeepsItsBytes() throws {
        let exif: [CFString: Any] = [kCGImagePropertyExifUserComment: "Screenshot"]
        let tiff: [CFString: Any] = [kCGImagePropertyTIFFSoftware: "Synthetic OS"]
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: exif, kCGImagePropertyTIFFDictionary: tiff,
            kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144,
        ]
        let png = try Self.resaved(SyntheticBitmap.screenshot(width: 400, height: 300, type: .png), type: .png,
                                   properties: properties)
        #expect(PastedImage.prepared(png, fileExtension: "png") == .init(data: png, fileExtension: "png"))
    }

    // Decided on the fields themselves, not on what ImageIO happens to write
    @Test func onlyFieldsThatIdentifyThePersonOrDeviceCount() {
        let harmlessExif: [String: Any] = [
            kCGImagePropertyExifUserComment as String: "Screenshot", kCGImagePropertyExifPixelXDimension as String: 400,
            kCGImagePropertyExifExposureTime as String: 0.01,
        ]
        let harmlessTIFF: [String: Any] = [
            kCGImagePropertyTIFFSoftware as String: "Synthetic OS", kCGImagePropertyTIFFOrientation as String: 1,
        ]
        let harmless: [CFString: Any] = [
            kCGImagePropertyExifDictionary: harmlessExif, kCGImagePropertyTIFFDictionary: harmlessTIFF,
            kCGImagePropertyOrientation: 1,
        ]
        #expect(!PastedImage.carriesPersonalMetadata(harmless))

        let personal: [(CFString, CFString)] = [
            (kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeOriginal),
            (kCGImagePropertyExifDictionary, kCGImagePropertyExifBodySerialNumber),
            (kCGImagePropertyExifDictionary, kCGImagePropertyExifCameraOwnerName),
            (kCGImagePropertyExifDictionary, kCGImagePropertyExifMakerNote),
            (kCGImagePropertyExifAuxDictionary, kCGImagePropertyExifAuxSerialNumber),
            (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFMake),
            (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFModel),
            (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist),
            (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFDateTime),
            (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCByline),
        ]
        for (dictionary, key) in personal {
            let fields: [String: Any] = [key as String: "x"]
            var properties = harmless
            properties[dictionary] = fields
            #expect(PastedImage.carriesPersonalMetadata(properties), "\(key)")
        }
        var located = harmless
        located[kCGImagePropertyGPSDictionary] = Self.phoneGPS
        #expect(PastedImage.carriesPersonalMetadata(located))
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
