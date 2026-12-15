import Foundation
import MailModel

struct PhoneAttachmentRef: Hashable {
    var thread: ThreadKey
    var attachmentID: String
}

struct PhoneShareRequest: Hashable {
    enum Kind: Hashable { case eml, pdf, link }
    var thread: ThreadKey
    var kind: Kind
    /// With `.eml`, the one message to share instead of the whole conversation.
    var message: MessageKey?

    init(thread: ThreadKey, kind: Kind, message: MessageKey? = nil) {
        self.thread = thread
        self.kind = kind
        self.message = message
    }
}
