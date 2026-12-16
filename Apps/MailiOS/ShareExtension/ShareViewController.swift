import SwiftUI
import UIKit

/// The share sheet's entry: a small confirm sheet with To and Subject. It writes what was shared to the App Group and
/// opens the app on a draft made from it.
final class ShareViewController: UIViewController {
    private var model: ShareModel?

    override func viewDidLoad() {
        super.viewDidLoad()
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let model = ShareModel(items: items, store: SharePayloadStore.appGroup())
        model.onFinish = { [weak self] opening in self?.finish(opening: opening) }
        model.onCancel = { [weak self] in self?.cancel() }
        self.model = model

        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        Task { await model.load() }
    }

    private func finish(opening url: URL?) {
        if let url { Self.open(url, from: self) }
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func cancel() {
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    /// A share extension has no public call for opening its app, so this asks the host's application object, as the
    /// responder chain reaches it. If that fails the draft still waits in the App Group, and the app opens it the next
    /// time it comes forward.
    private static func open(_ url: URL, from controller: UIViewController) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = controller
        while let current = responder {
            if current is UIApplication, current.responds(to: selector) {
                typealias Open = @convention(c) (AnyObject, Selector, URL, [UIApplication.OpenExternalURLOptionsKey: Any],
                                                 ((Bool) -> Void)?) -> Void
                let implementation = current.method(for: selector)
                let call = unsafeBitCast(implementation, to: Open.self)
                call(current, selector, url, [:], nil)
                return
            }
            responder = current.next
        }
    }
}
