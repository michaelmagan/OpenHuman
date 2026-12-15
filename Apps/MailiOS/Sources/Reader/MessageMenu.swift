import MailFeatures
import MailModel
import MailRender
import SwiftUI
import UIKit

/// The ellipsis menu on an open message: answer it, copy its sender, see its headers, and choose how it is drawn.
struct MessageMenu: View {
    let phone: PhoneMail
    let reader: ReaderModel
    let message: ReaderModel.Message
    @Binding var showsDetails: Bool
    @Environment(\.touch) private var theme

    var body: some View {
        let key = message.id
        let thread = reader.thread
        Menu {
            Button("Reply", systemImage: "arrowshape.turn.up.left") {
                _ = phone.compose.openReply(thread, mode: .reply, message: key)
            }
            Button("Reply all", systemImage: "arrowshape.turn.up.left.2") {
                _ = phone.compose.openReply(thread, mode: .replyAll, message: key)
            }
            Button("Forward", systemImage: "arrowshape.turn.up.right") {
                _ = phone.compose.openReply(thread, mode: .forward, message: key)
            }
            Divider()
            if let from = message.summary.from {
                Button("Copy address", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = ReaderFormatting.copyText(from, includingName: false)
                }
            }
            Button("Share as .eml", systemImage: "envelope") {
                phone.present(.share(PhoneShareRequest(thread: thread, kind: .eml, message: key)))
            }
            Toggle(isOn: $showsDetails) { Label("Details", systemImage: "info.circle") }
            if case .rendered(.html(let rendered)) = message.body {
                Divider()
                if rendered.hasRemoteContent {
                    switch message.imagesShown {
                    case nil:
                        Button("Load images", systemImage: "photo") { reader.loadImagesOnce(key) }
                    case .once?:
                        Button("Hide images", systemImage: "eye.slash") { reader.hideImages(key) }
                    case .allowlist?:
                        Button("Stop always loading images", systemImage: "eye.slash") {
                            Task { await reader.stopAlwaysLoadingImages(key) }
                        }
                    case .policy?:
                        EmptyView()
                    }
                }
                Toggle("Original spacing", isOn: Binding(get: { reader.keepsOriginalSpacing(key) },
                                                         set: { _ in reader.toggleOriginalSpacing(key) }))
                let original = message.colorOverride == .originalColors
                Toggle("Original colors", isOn: Binding(get: { original }, set: { _ in
                    Task { await reader.setColorOverride(original ? nil : .originalColors, for: key) }
                }))
                if theme.isDark {
                    let dark = message.colorOverride == .darkColors
                    Toggle("Dark colors", isOn: Binding(get: { dark }, set: { _ in
                        Task { await reader.setColorOverride(dark ? nil : .darkColors, for: key) }
                    }))
                }
            }
            if let item = message.accessory {
                Divider()
                Button(item.title, systemImage: "envelope.badge.shield.half.filled") { reader.activateAccessory(key) }
            }
            Divider()
            Button("Fold message", systemImage: "chevron.up") { reader.toggle(key) }
        } label: {
            Image(systemName: "ellipsis")
                .font(theme.smallIcon)
                .foregroundStyle(theme.textSecondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Message actions")
        .accessibilityIdentifier("reader.messageMenu")
    }
}
