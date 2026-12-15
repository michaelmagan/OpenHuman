import Foundation
import MailModel
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.

struct SplitPickerSheet: View {
    let phone: PhoneMail
    let threads: [ThreadKey]

    var body: some View { ComingSoonSheet(title: "Add to split") }
}

struct ImportanceExplainSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey

    var body: some View { ComingSoonSheet(title: "Why is this here") }
}

struct DomainRuleConfirmSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey

    var body: some View { ComingSoonSheet(title: "Block domain") }
}
