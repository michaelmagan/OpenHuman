import MailFeatures
import MailModel
import SwiftUI
import UniformTypeIdentifiers

/// Below the body: the signature, the quoted message of a reply or forward, and the attached files.
struct ComposeFooter: View {
    let phone: PhoneMail
    @Bindable var session: ComposeSession
    @Environment(\.touch) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space3) {
            if let preview = session.signaturePreview { signature(preview) }
            if !session.quotedHTML.isEmpty { quote }
            if !session.fileAttachments.isEmpty { attachments }
        }
        .padding(.horizontal, theme.tokens.space5)
        .padding(.vertical, theme.tokens.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func signature(_ preview: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space3) {
            Text(session.includesSignature ? preview : String(localized: "Signature removed for this message"))
                .font(theme.snippet)
                .foregroundStyle(session.includesSignature ? theme.textSecondary : theme.textTertiary)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(session.includesSignature ? "Remove" : "Add") { session.includesSignature.toggle() }
                .font(theme.snippet)
                .foregroundStyle(theme.textSecondary)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel(session.includesSignature ? "Remove signature" : "Add signature")
                .accessibilityIdentifier("compose.signature.toggle")
        }
        .accessibilityElement(children: .contain)
    }

    private var quote: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            Button { session.isQuoteExpanded.toggle() } label: {
                Image(systemName: "ellipsis")
                    .font(theme.smallIcon)
                    .foregroundStyle(theme.textSecondary)
                    .frame(width: 44, height: 32)
                    .background(Capsule().fill(theme.pill))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.isQuoteExpanded ? "Hide the quoted message" : "Show the quoted message")
            .accessibilityIdentifier("compose.quoteToggle")
            if session.isQuoteExpanded {
                let preview = QuotePreview(quotedText: session.quotedText, quotedHTML: session.quotedHTML)
                if !preview.header.isEmpty {
                    Text(preview.header)
                        .font(theme.snippet)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityIdentifier("compose.quoteAttribution")
                }
                if !preview.body.isEmpty {
                    HStack(alignment: .top, spacing: theme.tokens.space3) {
                        RoundedRectangle(cornerRadius: 1).fill(theme.elevatedBorder).frame(width: 2)
                        Text(preview.body)
                            .font(theme.snippet)
                            .foregroundStyle(theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var attachments: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            ForEach(session.fileAttachments, id: \.self) { attachment in
                AttachmentChip(attachment: attachment) { session.removeAttachment(attachment) }
            }
            Text(Self.summary(count: session.fileAttachments.count, bytes: session.attachmentBytes))
                .font(theme.caption)
                .foregroundStyle(session.attachmentBytes > AttachmentLimits.maxTotalBytes ? theme.textDanger : theme.textTertiary)
                .accessibilityIdentifier("compose.attachments.total")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Attachments")
    }

    nonisolated static func summary(count: Int, bytes: Int) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        let line = count == 1 ? String(localized: "1 attachment · \(size)") : String(localized: "\(count) attachments · \(size)")
        return bytes > AttachmentLimits.maxTotalBytes ? line + String(localized: " · over the 25 MB limit") : line
    }

    nonisolated static func symbol(filename: String, mimeType: String) -> String {
        let fileExtension = (filename as NSString).pathExtension
        let candidates = [fileExtension.isEmpty ? nil : UTType(filenameExtension: fileExtension), UTType(mimeType: mimeType)]
        guard let type = candidates.compactMap({ $0 }).first(where: { $0 != .data && !$0.isDynamic }) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle.angled" }
        if type.conforms(to: .calendarEvent) { return "calendar" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }
}

struct AttachmentChip: View {
    let attachment: DraftAttachmentInfo
    let remove: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        let size = ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file)
        HStack(spacing: theme.tokens.space3) {
            Image(systemName: ComposeFooter.symbol(filename: attachment.filename, mimeType: attachment.mimeType))
                .font(theme.smallIcon)
                .foregroundStyle(theme.accent)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: theme.tokens.radiusLG).fill(theme.accentSubtle))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.filename)
                    .font(theme.subject)
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(size)
                    .font(theme.caption)
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer(minLength: 0)
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .font(theme.smallIcon)
                    .foregroundStyle(theme.textTertiary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(attachment.filename)")
            .accessibilityIdentifier("compose.attachment.remove")
        }
        .padding(.leading, theme.tokens.space3)
        .background(RoundedRectangle(cornerRadius: theme.tokens.radiusXL).fill(theme.sunken))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(attachment.filename), \(size)")
    }
}
