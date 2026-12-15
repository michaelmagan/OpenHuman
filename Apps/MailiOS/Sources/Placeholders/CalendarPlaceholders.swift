import Foundation
import MailFeatures
import MailModel
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.

struct EventDetailSheet: View {
    let phone: PhoneMail
    let event: PhoneEventRef

    var body: some View { ComingSoonSheet(title: "Event") }
}

struct EventEditorSheet: View {
    let phone: PhoneMail
    let route: PhoneEventEditorRoute

    var body: some View { ComingSoonSheet(title: "Edit event") }
}

struct AvailabilitySheet: View {
    let phone: PhoneMail
    let session: ComposeSession.ID

    var body: some View { ComingSoonSheet(title: "Availability") }
}

struct SlotCardSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey

    var body: some View { ComingSoonSheet(title: "Suggested times") }
}

struct DayContextSheet: View {
    let phone: PhoneMail
    let day: Date

    var body: some View { ComingSoonSheet(title: "Day") }
}

struct PhoneEventRef: Hashable {
    var eventID: String
}

struct PhoneEventEditorRoute: Hashable {
    /// nil creates a new event
    var eventID: String?
    var start: Date?
}
