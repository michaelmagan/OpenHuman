import MailRender
import UIKit

/// A picture the writer placed in the body, with its decoded image and the bytes it was made from.
struct InlineImageContent {
    var image: UIImage
    var data: Data?
    var fileExtension: String

    static func load(_ url: URL?) -> InlineImageContent? {
        guard let url, let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
        return InlineImageContent(image: image, data: data, fileExtension: url.pathExtension.lowercased())
    }
}

/// Holds the size the author chose, which is also the size sent. Like the reader's max-width, it is shown smaller when
/// the column is narrower, and the chosen size comes back when the column widens again.
final class InlineImageAttachment: NSTextAttachment {
    var size: CGSize = .zero
    var natural: CGSize = .zero
    var maxFraction: CGFloat = 1

    func show(_ picture: UIImage) {
        image = picture
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment: CGRect,
                                   position: CGPoint) -> CGRect {
        CGRect(origin: .zero, size: shownSize(line: proposedLineFragment.width, container: textContainer,
                                              style: attributes[.paragraphStyle] as? NSParagraphStyle))
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
                                   glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        CGRect(origin: .zero, size: shownSize(line: lineFrag.width, container: textContainer, style: nil))
    }

    // The room is the line's, and never more than the column inside the paragraph's indents, so a quoted picture
    // keeps clear of the right edge too
    func shownSize(line: CGFloat, container: NSTextContainer?, style: NSParagraphStyle?) -> CGSize {
        var room = line > 1 && line.isFinite ? line : .greatestFiniteMagnitude
        if let container, container.size.width > 1, container.size.width < InlineImageSizing.maximumSide * 10 {
            room = min(room, Self.column(container.size.width - container.lineFragmentPadding * 2, style: style))
        }
        guard room < .greatestFiniteMagnitude else { return size }
        return InlineImageSizing.fit(size, maxWidth: room * maxFraction)
    }

    static func column(_ width: CGFloat, style: NSParagraphStyle?) -> CGFloat {
        guard let style else { return width }
        let lead = max(style.headIndent, style.firstLineHeadIndent, 0)
        let end = style.tailIndent > 0 ? min(width, style.tailIndent) : width + min(style.tailIndent, 0)
        return max(end - lead, 1)
    }
}
