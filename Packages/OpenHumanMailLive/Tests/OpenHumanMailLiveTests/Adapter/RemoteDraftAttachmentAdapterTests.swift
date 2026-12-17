import Foundation
import MailModel
import OpenHumanCore
import OpenHumanStore
import OpenHumanSync
import Testing
@testable import OpenHumanMailLive

// The compose window finds the bytes of a Gmail-only file by the attachment it shows. The attachment read with the
// draft and the one read with its Gmail parts must be the same value, part id included, or a kept draft loses the file.
@Test func aGmailPartReadForTheComposerIsTheAttachmentTheDraftShows() {
    let me = EmailAddress(email: "me@example.com")
    func scan(_ part: String) -> DraftAttachment {
        DraftAttachment(filename: "scan.pdf", mimeType: "application/pdf", size: 18, isInline: false,
                        remotePartID: part, remoteMessageID: "m1")
    }
    let stored = [scan("1"), scan("2")]
    let content = DraftContent(from: me, to: [], cc: [], bcc: [], subject: "Two scans", bodyHTML: "", bodyText: "",
                               attachments: stored)

    let shown = MailStoreAdapter.fields(content).attachments
    let read = stored.map { MailStoreCommands.remoteAttachment(RemoteDraftPart(attachment: $0, data: Data("x".utf8))) }

    #expect(read.map(\.attachment) == shown)
    #expect(read.map(\.attachment.remotePartID) == ["1", "2"])
    #expect(read.map(\.attachment.remoteMessageID) == ["m1", "m1"])
}
