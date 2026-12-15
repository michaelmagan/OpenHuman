import MailModel
import UIKit
import WebKit

/// Knows which web view shows which message, so Find can open the system find bar on the right one.
@MainActor
final class ReaderFindRouter {
    private struct Entry {
        weak var view: WKWebView?
    }

    private var entries: [MessageKey: Entry] = [:]

    func register(_ view: WKWebView, for key: MessageKey) {
        entries[key] = Entry(view: view)
    }

    func unregister(_ view: WKWebView, for key: MessageKey) {
        if entries[key]?.view === view { entries[key] = nil }
    }

    /// Opens the find bar on the preferred message, else on the last message in `order` that has a web view.
    @discardableResult
    func present(preferring key: MessageKey?, order: [MessageKey]) -> Bool {
        let candidates = ([key].compactMap { $0 } + order.reversed()).compactMap { entries[$0]?.view }
        guard let view = candidates.first, let interaction = view.findInteraction else { return false }
        _ = view.becomeFirstResponder()
        interaction.presentFindNavigator(showingReplace: false)
        return true
    }
}
