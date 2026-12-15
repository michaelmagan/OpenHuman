import Foundation
import MailModel
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.

struct LabelPickerSheet: View {
    let phone: PhoneMail
    let threads: [ThreadKey]

    var body: some View { ComingSoonSheet(title: "Label") }
}

struct MovePickerSheet: View {
    let phone: PhoneMail
    let threads: [ThreadKey]

    var body: some View { ComingSoonSheet(title: "Move to") }
}

struct TimePickerSheet: View {
    let phone: PhoneMail
    let request: PhoneTimePickRequest

    var body: some View { ComingSoonSheet(title: "Pick a time") }
}

struct GetMeToZeroSheet: View {
    let phone: PhoneMail

    var body: some View { ComingSoonSheet(title: "Get me to zero") }
}

struct BatchSendSheet: View {
    let phone: PhoneMail

    var body: some View { ComingSoonSheet(title: "Send drafts") }
}

struct ActionsSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey?

    var body: some View { ComingSoonSheet(title: "Actions") }
}

struct ReviewQueueScreen: View {
    let phone: PhoneMail

    var body: some View { ComingSoonSheet(title: "Review queue") }
}

enum PhoneTimePurpose: Hashable { case snooze, remind, sendLater }

struct PhoneTimePickRequest: Hashable {
    var purpose: PhoneTimePurpose
    var threads: [ThreadKey]
}
