import Foundation

/// The reasons a scheduled reply is held instead of sent, as stored in the draft's error. Each is a fragment: the
/// composer and batch send put "Not sent: " in front of it.
public enum ScheduledSendHold {
    public static let trashReason = "the conversation is in Trash"
    public static let spamReason = "the conversation is in Spam"
    public static let deletedReason = "the conversation was deleted"
    /// Not a hold: the conversation came back after the scheduled time, so the draft waits for the user instead.
    public static let passedReason = "the scheduled time passed while the conversation was in Trash or Spam"

    public static let reasons = [trashReason, spamReason, deletedReason]

    /// Whether a draft's error marks a scheduled send held because of where its conversation is.
    public static func isHold(_ error: String?) -> Bool {
        guard let error else { return false }
        return reasons.contains(error)
    }
}
