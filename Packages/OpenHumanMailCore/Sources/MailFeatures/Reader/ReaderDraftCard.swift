import Foundation
import MailModel
import MailRender

/// What a conversation shows for one of its unsent drafts, after its messages.
public struct ReaderDraftCard: Equatable, Sendable {
    public let id: DraftKey
    public let title: String
    public let recipients: String
    public let preview: String
    public let status: String?
    public let updatedAt: Date

    public static let previewLimit = 280

    public init(_ draft: DraftSummary) {
        id = draft.id
        title = draft.review == .pending ? String(localized: "Suggested draft") : String(localized: "Draft")
        let names = (draft.fields.to + draft.fields.cc + draft.fields.bcc).map(RecipientParser.displayName)
        recipients = names.isEmpty ? String(localized: "No recipients")
                                   : String(localized: "to \(names.joined(separator: ", "))")
        preview = Self.preview(draft.fields)
        status = draft.status == .failed ? String(localized: "Not sent") : nil
        updatedAt = draft.updatedAt
    }

    /// The draft's own words on one line: the quoted message it answers is left out.
    public static func preview(_ fields: DraftFields) -> String {
        var text = ""
        if !fields.bodyHTML.isEmpty {
            text = PlainTextExtractor.text(fromHTML: QuoteSplit.splitHTML(fields.bodyHTML).own)
        }
        if text.allSatisfy(\.isWhitespace), let plain = fields.bodyText { text = ownText(plain) }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > previewLimit else { return line }
        return String(line.prefix(previewLimit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    // A plain-text body ends its own part at the first quoted line or at the attribution line before it
    static func ownText(_ text: String) -> String {
        var own: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(">") || trimmed.hasPrefix("---------- Forwarded message") { break }
            if trimmed.hasPrefix("On "), trimmed.hasSuffix("wrote:") { break }
            own.append(line)
        }
        return own.joined(separator: "\n")
    }

    public var accessibilityLabel: String {
        var parts = [title, recipients]
        if let status { parts.append(status) }
        if !preview.isEmpty { parts.append(preview) }
        return parts.joined(separator: ", ")
    }
}
