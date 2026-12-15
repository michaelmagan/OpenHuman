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
}
