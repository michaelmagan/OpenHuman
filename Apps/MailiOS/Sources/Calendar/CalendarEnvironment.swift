import Foundation
import MailFakes
import MailFeatures
import MailModel

/// Helpers the composition root and the calendar screens share.
enum CalendarEnvironment {
    static let fakeCalendarArgument = "-UseFakeCalendar"

    static func usesFakeCalendar(_ arguments: [String]) -> Bool {
        arguments.contains(fakeCalendarArgument)
    }

    /// The sample calendar for screenshots and UI tests; nil in a normal launch.
    static func fakeCalendar(arguments: [String], now: Date = Date(), timeZone: TimeZone = .current) -> FakeCalendar? {
        usesFakeCalendar(arguments) ? FakeCalendar.sample(now: now, timeZone: timeZone) : nil
    }
}

/// The connection model behind the connect card, the calendar screen and the settings row. One per phone.
enum PhoneCalendarConnection {
    @MainActor
    static func model(for phone: PhoneMail) -> CalendarSettingsModel {
        if let existing = phone.services.resolve(CalendarSettingsModel.self) { return existing }
        let model = CalendarSettingsModel(environment: phone.environment)
        model.start()
        phone.services.register(model)
        return model
    }
}
