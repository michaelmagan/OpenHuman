import Foundation
import MailFeatures
import MailModel
import SwiftUI

/// Names an event to show: its copy key (or id), the calendar that holds it, and a day to open the window around.
struct PhoneEventRef: Hashable {
    var eventID: String
    var calendarKey: String?
    var day: Date?

    init(eventID: String, calendarKey: String? = nil, day: Date? = nil) {
        self.eventID = eventID
        self.calendarKey = calendarKey
        self.day = day
    }
}

struct PhoneEventEditorRoute: Hashable {
    /// nil creates a new event
    var eventID: String?
    var start: Date?
    var calendarKey: String?
    /// Begins the event from a conversation.
    var thread: ThreadKey?
    /// The sidebar already holds the event being made (a scheduling reply or a duplicate began it).
    var adoptsDraft: Bool

    init(eventID: String? = nil, start: Date? = nil, calendarKey: String? = nil, thread: ThreadKey? = nil,
         adoptsDraft: Bool = false) {
        self.eventID = eventID
        self.start = start
        self.calendarKey = calendarKey
        self.thread = thread
        self.adoptsDraft = adoptsDraft
    }
}
