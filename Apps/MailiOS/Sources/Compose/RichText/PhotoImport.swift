import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Turns what the Photos picker, the camera or the pasteboard hands over into a picture the message can carry:
/// png, jpg or gif (see `InlineImages.fileExtensions`), no larger than `maxLongEdge` points on its long side.
enum PhotoImport {
    static let maxLongEdge: CGFloat = 2048
    static let jpegQuality: CGFloat = 0.85

    /// Bytes from the Photos picker. HEIC and HEIF become JPEG; png, gif and upright jpeg pass through when small.
    static func prepare(data: Data) -> (data: Data, fileExtension: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
              let kind = UTType(type as String) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let small = max(width, height) <= Double(maxLongEdge)
        if small, kind.conforms(to: .png) { return (data, "png") }
        if small, kind.conforms(to: .gif) { return (data, "gif") }
        if small, kind.conforms(to: .jpeg), orientation == 1 { return (data, "jpg") }
        guard let image = UIImage(data: data) else { return nil }
        return encode(scaled(image, maxLongEdge: maxLongEdge), preferringPNG: kind.conforms(to: .png))
    }

    /// A decoded picture, such as one on the pasteboard or from the camera.
    static func prepare(image: UIImage) -> (data: Data, fileExtension: String)? {
        encode(scaled(image, maxLongEdge: maxLongEdge), preferringPNG: hasAlpha(image))
    }

    static func hasAlpha(_ image: UIImage) -> Bool {
        guard let alpha = image.cgImage?.alphaInfo else { return false }
        switch alpha {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    static func encode(_ image: UIImage, preferringPNG: Bool) -> (data: Data, fileExtension: String)? {
        if preferringPNG, let png = image.pngData() { return (png, "png") }
        guard let jpeg = image.jpegData(compressionQuality: jpegQuality) else { return nil }
        return (jpeg, "jpg")
    }

    /// Scaled down to fit, never up, and redrawn upright at scale 1 so the pixel size is the point size.
    static func scaled(_ image: UIImage, maxLongEdge: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let factor = min(1, maxLongEdge / max(size.width, size.height))
        let target = CGSize(width: max(1, (size.width * factor).rounded()), height: max(1, (size.height * factor).rounded()))
        if factor == 1, image.imageOrientation == .up, image.scale == 1 { return image }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// The system camera. The simulator has none, so callers check `isAvailable` first.
struct CameraPicker: UIViewControllerRepresentable {
    let picked: (UIImage) -> Void
    let cancelled: () -> Void

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(picked: picked, cancelled: cancelled) }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let picked: (UIImage) -> Void
        let cancelled: () -> Void

        init(picked: @escaping (UIImage) -> Void, cancelled: @escaping () -> Void) {
            self.picked = picked
            self.cancelled = cancelled
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard let image = info[.originalImage] as? UIImage else {
                cancelled()
                return
            }
            picked(image)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            cancelled()
        }
    }
}
