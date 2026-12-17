import Foundation
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

// A draft read while a body part Gmail sent by attachment ID could not be downloaded holds a body without that part:
// empty, or the plain-text version shown as HTML. Earlier builds also listed the part as a body.html or body.txt file.
// Such a copy is not the draft the user wrote, and must not replace Gmail's complete one.
enum DegradedDraftBody {
    // Whether the local copy alone has one of those shapes, so a send reads Gmail's whole copy to tell
    static func mayBe(_ local: DraftContent) -> Bool {
        if local.attachments.contains(where: listsBodyPart) { return true }
        if local.bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return local.bodyHTML == GmailMapper.textAsHTML(local.bodyText ?? "")
    }

    // Whether `local` is what this Gmail message reads as without the body parts Gmail sent by attachment ID, while
    // those parts hold the shown body. `message` is a full read before any part was downloaded.
    static func matches(_ local: DraftContent, unfilled message: GmailMessage) -> Bool {
        guard let payload = message.payload, BodyPartFetcher.mayHavePending(payload),
              let parsed = try? MIMEParser.parse(gmailPayload: payload.mimePart, options: .init(attachmentData: false)),
              !parsed.pendingBodyParts.isEmpty else { return false }
        let pending = Set(parsed.pendingBodyParts.map(\.partID))
        let listed = local.attachments.contains { attachment in
            guard listsBodyPart(attachment), attachment.remoteMessageID == message.id,
                  let part = attachment.remotePartID else { return false }
            return pending.contains(part)
        }
        if listed { return true }
        // A pending plain-text version next to a shown HTML version leaves the body whole
        guard parsed.htmlBody == nil else { return false }
        // A plain-text-only draft has no HTML either way, so the text tells the unfilled copy from the filled one
        let body = GmailMapper.draftBody(parsed)
        return local.bodyHTML == body.html && (local.bodyText ?? "") == (body.text ?? "")
    }

    private static func listsBodyPart(_ attachment: DraftAttachment) -> Bool {
        guard attachment.remotePartID != nil else { return false }
        let type = attachment.mimeType.lowercased()
        return type == "text/html" || type == "text/plain"
    }
}
