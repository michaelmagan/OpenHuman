import Foundation
import MailFeatures
import MailModel
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.

struct FromPickerSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID

    var body: some View { ComingSoonSheet(title: "From") }
}

struct AttachmentSourceSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID

    var body: some View { ComingSoonSheet(title: "Add attachment") }
}

struct SendLaterSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID

    var body: some View { ComingSoonSheet(title: "Send later") }
}

struct SnippetPickerSheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID

    var body: some View { ComingSoonSheet(title: "Snippets") }
}
