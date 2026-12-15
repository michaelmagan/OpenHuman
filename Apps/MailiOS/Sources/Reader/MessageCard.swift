import MailFeatures
import MailModel
import MailRender
import SwiftUI
import UIKit

struct MessageCard: View {
    let phone: PhoneMail
    let reader: ReaderModel
    let message: ReaderModel.Message
    let me: Set<String>
    let find: ReaderFindRouter
    @State private var showsDetails = false
    @Environment(\.touch) private var theme

    private var summary: MessageSummary { message.summary }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            HStack(alignment: .top, spacing: theme.tokens.space2) {
                Button { reader.toggle(message.id) } label: { header }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint(message.isExpanded ? "Folds the message" : "Opens the message")
                if message.isExpanded { MessageMenu(phone: phone, reader: reader, message: message, showsDetails: $showsDetails) }
            }
            if message.isExpanded {
                if showsDetails { details }
                if let item = message.accessory {
                    Button { reader.activateAccessory(message.id) } label: {
                        Text(item.title)
                            .font(theme.subject.weight(.semibold))
                            .foregroundStyle(theme.textLink)
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.accessibilityLabel)
                    .accessibilityIdentifier("reader.unsubscribe")
                }
                ReaderCalendarCards(phone: phone, reader: reader, message: message)
                if case .rendered(.html(let rendered)) = message.body {
                    RemoteImagesBanner(reader: reader, message: message, rendered: rendered)
                }
                MessageBody(phone: phone, reader: reader, message: message, find: find)
                    .padding(.top, theme.tokens.space1)
                let files = ReaderFormatting.tiles(summary.attachments, shownInline: inlineIDs)
                if !files.isEmpty { AttachmentList(phone: phone, thread: reader.thread, files: files) }
            }
        }
        .padding(theme.tokens.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .accessibilityElement(children: .contain)
    }

    private var inlineIDs: [String] {
        if case .rendered(.html(let rendered)) = message.body { return rendered.inlineContentIDs }
        return []
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space1) {
            ForEach(Array(ReaderFormatting().headerLines(summary).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space3) {
                    Text(line.label)
                        .font(theme.caption)
                        .foregroundStyle(theme.textTertiary)
                        .frame(width: 44, alignment: .leading)
                    Text(line.value)
                        .font(theme.caption)
                        .foregroundStyle(theme.textSecondary)
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(theme.tokens.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD).fill(theme.sunken))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: theme.tokens.space1) {
            HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space2) {
                Text(sender)
                    .font(theme.senderUnread)
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                if summary.isUnread {
                    Circle().fill(theme.unreadDot).frame(width: 8, height: 8)
                        .accessibilityLabel("Unread")
                }
                Spacer(minLength: theme.tokens.space2)
                Text(phone.formatting.listDate(summary.date, now: Date()))
                    .font(theme.date)
                    .foregroundStyle(theme.textTertiary)
                    .fixedSize()
            }
            if message.isExpanded {
                Text(phone.formatting.recipientsLine(summary, me: me))
                    .font(theme.caption)
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(2)
            } else {
                Text(summary.snippet)
                    .font(theme.snippet)
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var sender: String {
        guard let from = summary.from else { return "(no sender)" }
        if me.contains(from.email.lowercased()) { return "Me" }
        return from.name.flatMap { $0.isEmpty ? nil : $0 } ?? from.email
    }
}

struct MessageBody: View {
    let phone: PhoneMail
    let reader: ReaderModel
    let message: ReaderModel.Message
    let find: ReaderFindRouter
    @Environment(\.touch) private var theme

    var body: some View {
        let key = message.id
        switch message.body {
        case .notLoaded, .fetching:
            ProgressView()
                .tint(theme.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityLabel("Loading the message")
        case .failed(let reason):
            Text("Couldn't load this message. \(reason)")
                .font(theme.body)
                .foregroundStyle(theme.textWarning)
        case .rendered(.empty):
            Text(message.summary.snippet.isEmpty ? "This message has no text." : message.summary.snippet)
                .font(theme.body)
                .foregroundStyle(theme.textSecondary)
        case .rendered(.plain(let document)):
            PlainMessageText(layout: PlainTextLayout(document), showsFolded: message.quotesExpanded,
                             register: { find.register($0, for: key) }, unregister: { find.unregister($0, for: key) }) {
                reader.toggleQuotedText(key)
            }
        case .rendered(.html(let rendered)):
            MessageWebBody(rendered: rendered, readerTextSize: theme.tokens.typeReader.size,
                           imagesAllowed: message.imagesShown != nil, quotesExpanded: message.quotesExpanded,
                           inlineParts: inlineSource(rendered),
                           register: { find.register($0, for: key) }, unregister: { find.unregister($0, for: key) },
                           toggleQuotes: { reader.toggleQuotedText(key) }) { url in
                phone.follow(url, in: rendered)
            }
        }
    }

    private func inlineSource(_ rendered: RenderedMessage) -> InlineImageSource? {
        guard !rendered.inlineContentIDs.isEmpty else { return nil }
        let key = message.id
        return InlineImageSource(attachments: message.summary.attachments) { [weak reader] attachment in
            guard let reader else { throw CancellationError() }
            return try await reader.attachmentFile(attachment, of: key)
        }
    }
}

struct PlainMessageText: View {
    let layout: PlainTextLayout
    let showsFolded: Bool
    var register: (UITextView) -> Void = { _ in }
    var unregister: (UITextView) -> Void = { _ in }
    let toggleFolded: () -> Void
    @Environment(\.touch) private var theme

    var body: some View {
        let end = showsFolded ? layout.lines.count : (layout.foldStart ?? layout.lines.count)
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            PlainTextView(text: text(layout.lines[0..<end]), register: register, unregister: unregister)
            if layout.foldStart != nil, !showsFolded {
                Button(action: toggleFolded) {
                    Image(systemName: "ellipsis")
                        .font(theme.smallIcon)
                        .foregroundStyle(theme.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(Capsule().fill(theme.sunken))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show quoted text")
            }
        }
    }

    private func text(_ lines: ArraySlice<PlainTextLayout.Line>) -> NSAttributedString {
        let font = theme.tokens.typeBody.scaledUIFont
        let out = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let color: Color = switch line.role {
            case .body: theme.textPrimary
            case .quote: theme.textSecondary
            case .signature: theme.textTertiary
            }
            out.append(NSAttributedString(string: (index == 0 ? "" : "\n") + line.text,
                                          attributes: [.font: font, .foregroundColor: UIColor(color)]))
        }
        return out
    }
}
