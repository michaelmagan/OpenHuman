import Foundation

/// The file name an inline picture carries inside an attributed string, and the content id read back from it.
public enum InlineImageNames {
    public static func attachmentName(contentID: String, fileExtension: String) -> String {
        fileExtension.isEmpty ? contentID : contentID + "." + fileExtension
    }

    public static func contentID(fromAttachmentName name: String) -> String? {
        // Everything before the last dot; Foundation keeps a name that is only an extension, such as ".png", whole
        let base = name.lastIndex(of: ".").map { String(name[..<$0]) } ?? name
        return base.isEmpty ? nil : base
    }
}
