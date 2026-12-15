import MailFeatures
import MailModel
import MailRender
import SwiftUI

/// Under a message header: "Remote images hidden" with Load images / Always from this sender, or what was shown.
/// The choices are `ReaderModel`'s, so they use the same settings as the Mac.
struct RemoteImagesBanner: View {
    let reader: ReaderModel
    let message: ReaderModel.Message
    let rendered: RenderedMessage
    @Environment(\.touch) private var theme

    var body: some View {
        if rendered.hasRemoteContent {
            if let source = message.imagesShown { shown(source) } else { hidden }
        }
    }

    private var hidden: some View {
        let entry = reader.alwaysEntry(for: message.id)
        return VStack(alignment: .leading, spacing: theme.tokens.space2) {
            HStack(spacing: theme.tokens.space2) {
                Image(systemName: "eye.slash").font(theme.smallIcon).foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
                Text(ReaderFormatting.imagesHiddenText(blockedCount: rendered.blockedCount))
                    .font(theme.snippet)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: theme.tokens.space5) {
                linkButton("Load images") { reader.loadImagesOnce(message.id) }
                    .accessibilityIdentifier("reader.loadImages")
                if let entry {
                    let name = RemoteContentPolicy.displayName(ofEntry: entry)
                    linkButton(entry.hasPrefix("@") ? "Always for \(name)" : "Always from \(name)") {
                        Task { await reader.alwaysLoadImages(message.id) }
                    }
                    .accessibilityHint(reader.remembersChoices
                        ? "Settings, Privacy lists this sender. " + RemoteContentPolicy.unverifiedSenderNote
                        : "Until the app closes. " + RemoteContentPolicy.unverifiedSenderNote)
                }
            }
        }
        .padding(theme.tokens.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD).fill(theme.sunken))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func shown(_ source: RemoteContentPolicy.Source) -> some View {
        HStack(spacing: theme.tokens.space2) {
            Text(ReaderFormatting.imagesShownText(source: source, trackerCount: rendered.trackerCount))
                .font(theme.date)
                .foregroundStyle(theme.textTertiary)
            switch source {
            case .once:
                linkButton("Hide") { reader.hideImages(message.id) }
            case .allowlist:
                linkButton("Stop") { Task { await reader.stopAlwaysLoadingImages(message.id) } }
            case .policy:
                EmptyView()
            }
            Spacer(minLength: 0)
        }
    }

    private func linkButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(theme.subject.weight(.semibold))
                .foregroundStyle(theme.textLink)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
