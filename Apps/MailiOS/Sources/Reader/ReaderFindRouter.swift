import MailModel
import UIKit
import WebKit

/// Knows which view shows which message, so Find can open the system find bar on the right one.
@MainActor
final class ReaderFindRouter {
    private struct Entry {
        weak var view: UIView?
        let interaction: @MainActor (UIView) -> UIFindInteraction?
    }

    private var entries: [MessageKey: Entry] = [:]

    func register(_ view: WKWebView, for key: MessageKey) {
        entries[key] = Entry(view: view, interaction: { ($0 as? WKWebView)?.findInteraction })
    }

    func register(_ view: UITextView, for key: MessageKey) {
        entries[key] = Entry(view: view, interaction: { ($0 as? UITextView)?.findInteraction })
    }

    func unregister(_ view: UIView, for key: MessageKey) {
        if entries[key]?.view === view { entries[key] = nil }
    }

    /// Opens the find bar on the preferred message, else on the last message in `order` that has a view.
    @discardableResult
    func present(preferring key: MessageKey?, order: [MessageKey]) -> Bool {
        let candidates = ([key].compactMap { $0 } + order.reversed()).compactMap { entries[$0] }
        for entry in candidates {
            guard let view = entry.view, let interaction = entry.interaction(view) else { continue }
            _ = view.becomeFirstResponder()
            interaction.presentFindNavigator(showingReplace: false)
            return true
        }
        return false
    }
}
