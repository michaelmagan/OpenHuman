import Foundation
import MailFeatures
import MailModel

enum PhoneTimePurpose: Hashable { case snooze, remind, sendLater }

extension PhoneTimePurpose {
    var kind: TimePickerKind {
        switch self {
        case .snooze: .snooze
        case .remind: .remind
        case .sendLater: .sendLater
        }
    }

    init(_ kind: TimePickerKind) {
        switch kind {
        case .snooze: self = .snooze
        case .remind: self = .remind
        case .sendLater: self = .sendLater
        }
    }
}

/// Asks for a time. Any screen can present it with `phone.present(.timePicker(request))` or
/// `phone.presentNested(...)`.
///
/// Without `onChoose`, a snooze or reminder is applied to `threads`. With `onChoose`, the picker only reports the
/// choice, which is how a draft's send-later time or a reminder on a draft is taken. `model` carries a picker that
/// is already wired by the shared overlay code.
struct PhoneTimePickRequest: Hashable {
    let id = UUID()
    var purpose: PhoneTimePurpose
    var threads: [ThreadKey]
    /// Initial state of "only if no reply" for reminders and send later; nil keeps the default for the purpose.
    var onlyIfNoReply: Bool?
    var onChoose: (@MainActor (TimeChoice) -> Void)?
    var model: TimePickerModel?

    init(purpose: PhoneTimePurpose, threads: [ThreadKey], onlyIfNoReply: Bool? = nil,
         onChoose: (@MainActor (TimeChoice) -> Void)? = nil, model: TimePickerModel? = nil) {
        self.purpose = purpose
        self.threads = threads
        self.onlyIfNoReply = onlyIfNoReply
        self.onChoose = onChoose
        self.model = model
    }

    static func == (lhs: PhoneTimePickRequest, rhs: PhoneTimePickRequest) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}
