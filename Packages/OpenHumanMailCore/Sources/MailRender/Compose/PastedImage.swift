import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Why: a pasted photo arrives as a full-size bitmap, and saving it as PNG made one paste 15-30 MB, over the send limit
// with base64; photos become JPEG and every picture is capped in pixels, while screenshots (JPEG blurs their text),
// other few-colour pictures and pictures with transparency stay PNG
public enum PastedImage {
    public static let maximumPixelSide = min(2 * Int(InlineImageSizing.maximumSide), 3_000)
    public static let photoPixelCount = 1_000_000
    public static let jpegQuality = 0.8

    public struct Prepared: Equatable, Sendable {
        public var data: Data
        public var fileExtension: String
    }

    // Returns the bytes unchanged when they cannot be read, move (GIF), or are already small enough as they are and
    // carry no personal metadata
    public static func prepared(_ data: Data, fileExtension: String) -> Prepared {
        let original = Prepared(data: data, fileExtension: fileExtension)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let typeID = CGImageSourceGetType(source) as String?, let type = UTType(typeID),
              !type.conforms(to: .gif), CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return original }
        let longest = max(width, height)
        let scales = longest > maximumPixelSide
        let isJPEG = type.conforms(to: .jpeg)
        let personal = carriesPersonalMetadata(properties)
        if !scales, !personal, isJPEG || width * height <= photoPixelCount { return original }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(longest, maximumPixelSide),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return original }
        // A JPEG re-encoded only to drop its metadata stays a JPEG
        let photo = (isJPEG && !scales) || (width * height > photoPixelCount && isOpaque(image) && !looksDrawn(image))
        guard let encoded = photo ? jpeg(image) : png(image) else { return original }
        if !scales, !personal, encoded.count >= data.count { return original }
        return Prepared(data: encoded, fileExtension: photo ? "jpg" : "png")
    }

    // EXIF fields an encoder writes about the bitmap itself; any other field (dates, camera, lens, serial numbers,
    // owner, comments) describes the person or the device
    static let bitmapExifKeys = Set([
        kCGImagePropertyExifColorSpace, kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
        kCGImagePropertyExifVersion, kCGImagePropertyExifFlashPixVersion, kCGImagePropertyExifComponentsConfiguration,
    ].map { $0 as String })
    static let personalTIFFKeys = [
        kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFSoftware, kCGImagePropertyTIFFArtist,
        kCGImagePropertyTIFFCopyright, kCGImagePropertyTIFFDateTime, kCGImagePropertyTIFFHostComputer,
        kCGImagePropertyTIFFImageDescription,
    ].map { $0 as String }

    // Why: a phone photo carries where and when it was taken and the device it came from, and the recipient would get
    // all of it. A picture that is not upright also needs its rotation applied, as Outlook for Windows ignores the tag
    static func carriesPersonalMetadata(_ properties: [CFString: Any]) -> Bool {
        if let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any], !gps.isEmpty { return true }
        if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, orientation != 1 { return true }
        if let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any], !iptc.isEmpty { return true }
        if let apple = properties[kCGImagePropertyMakerAppleDictionary] as? [CFString: Any], !apple.isEmpty { return true }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [String: Any] {
            let orientation = (tiff[kCGImagePropertyTIFFOrientation as String] as? NSNumber)?.intValue
            if let orientation, orientation != 1 { return true }
            if personalTIFFKeys.contains(where: { tiff[$0] != nil }) { return true }
        }
        if let exif = properties[kCGImagePropertyExifDictionary] as? [String: Any],
           exif.keys.contains(where: { !bitmapExifKeys.contains($0) }) {
            return true
        }
        return false
    }

    static func isOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return true
        default: break
        }
        // A declared alpha channel is often fully opaque (a bitmap converted to PNG keeps one), so look at the pixels
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = pixels.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for index in stride(from: 3, to: width * height * 4, by: 4) where bytes[index] != 255 { return false }
        return true
    }

    static let sampleSide = 64
    static let drawnColourLimit = 256
    static let drawnRepeatShare = 0.5
    // RGB bytes of an RGBX pixel read as a little-endian word; the skipped byte is undefined
    static let colourMask: UInt32 = 0x00FF_FFFF

    // A screenshot, chart or diagram: few exact colours, or large flat areas where neighbouring samples repeat
    // exactly. Samples a nearest-neighbour 64 by 64 grid, so the colours are the picture's own, not blends
    static func looksDrawn(_ image: CGImage) -> Bool {
        let side = sampleSide
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = context.data else { return false }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let words = pixels.bindMemory(to: UInt32.self, capacity: side * side)
        var colours = Set<UInt32>()
        var repeats = 0
        for row in 0..<side {
            for column in 0..<side {
                let colour = words[row * side + column] & Self.colourMask
                colours.insert(colour)
                if column > 0, colour == words[row * side + column - 1] & Self.colourMask { repeats += 1 }
            }
        }
        let share = Double(repeats) / Double(side * (side - 1))
        return colours.count <= drawnColourLimit || share >= drawnRepeatShare
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        guard let flat = context.makeImage() else { return nil }
        return encode(flat, type: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality: jpegQuality])
    }

    static func png(_ image: CGImage) -> Data? {
        encode(image, type: .png, properties: [:])
    }

    static func encode(_ image: CGImage, type: UTType, properties: [CFString: Any]) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out as CFMutableData, type.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}
