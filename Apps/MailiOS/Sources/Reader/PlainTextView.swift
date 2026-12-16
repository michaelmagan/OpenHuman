import MailRender
import MailTheme
import SwiftUI
import UIKit

/// A plain-text message as selectable text that the system find bar can search.
struct PlainTextView: UIViewRepresentable {
    let text: NSAttributedString
    var register: (UITextView) -> Void = { _ in }
    var unregister: (UITextView) -> Void = { _ in }
    /// Called with a tapped link; the text view never opens URLs itself.
    var follow: (URL) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.isFindInteractionEnabled = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.unregister = unregister
        context.coordinator.follow = follow
        view.delegate = context.coordinator
        register(view)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.unregister = unregister
        context.coordinator.follow = follow
        if !view.attributedText.isEqual(to: text) { view.attributedText = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let fit = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fit.height))
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.unregister(view)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var unregister: (UITextView) -> Void = { _ in }
        var follow: (URL) -> Void = { _ in }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem,
                      defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            return UIAction { [weak self] _ in self?.follow(url) }
        }
    }
}

extension TypeStyle {
    /// The style as a font that follows the Dynamic Type size, for text that UIKit draws.
    var scaledUIFont: UIFont {
        let weight: UIFont.Weight = switch self.weight {
        case ..<150: .ultraLight
        case ..<250: .thin
        case ..<350: .light
        case ..<450: .regular
        case ..<550: .medium
        case ..<650: .semibold
        case ..<750: .bold
        case ..<850: .heavy
        default: .black
        }
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        let font: UIFont
        switch family {
        case .system:
            font = base
        case .systemSerif:
            font = base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: size) } ?? base
        case .systemRounded:
            font = base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? base
        case .systemMono:
            font = base.fontDescriptor.withDesign(.monospaced).map { UIFont(descriptor: $0, size: size) } ?? base
        case .named(let name):
            font = UIFont(name: name, size: size) ?? base
        }
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: font)
    }
}
