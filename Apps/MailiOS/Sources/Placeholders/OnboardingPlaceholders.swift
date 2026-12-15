import Foundation
import MailModel
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.

struct WelcomeTourScreen: View {
    let phone: PhoneMail

    var body: some View { ComingSoonSheet(title: "Welcome") }
}

struct PermissionsSheet: View {
    let phone: PhoneMail

    var body: some View { ComingSoonSheet(title: "Permissions") }
}

struct FeedbackSheet: View {
    let phone: PhoneMail

    var body: some View { ComingSoonSheet(title: "Send feedback") }
}
