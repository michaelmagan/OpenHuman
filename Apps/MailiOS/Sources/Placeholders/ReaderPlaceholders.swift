import Foundation
import MailModel
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.

struct ContextSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey

    var body: some View { ComingSoonSheet(title: "Context") }
}

struct AttachmentPreviewSheet: View {
    let phone: PhoneMail
    let attachment: PhoneAttachmentRef

    var body: some View { ComingSoonSheet(title: "Attachment") }
}

struct ShareSheet: View {
    let phone: PhoneMail
    let request: PhoneShareRequest

    var body: some View { ComingSoonSheet(title: "Share") }
}

struct PhoneAttachmentRef: Hashable {
    var thread: ThreadKey
    var attachmentID: String
}

struct PhoneShareRequest: Hashable {
    enum Kind: Hashable { case eml, pdf, link }
    var thread: ThreadKey
    var kind: Kind
}
