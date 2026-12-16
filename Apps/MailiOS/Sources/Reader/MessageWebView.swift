import MailModel
import MailRender
import SwiftUI
import UIKit
import WebKit

@MainActor
final class PhoneReaderWebKit {
    static let shared = PhoneReaderWebKit()

    enum Mode: Hashable { case blocked, imagesAllowed }

    static let ruleListIdentifier = "dev.openhuman.mail.ios.block-all-remote.v1"
    static let blockAllRemoteRules = """
    [{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}]
    """
    static let imagesRuleListIdentifier = "dev.openhuman.mail.ios.images-only.v1.t\(TrackerList.version)"
    // Why: with images allowed, everything but images stays blocked and known trackers are blocked as well
    static var imagesOnlyRules: String {
        let nonImage = #"{"trigger":{"url-filter":"^https?://","resource-type":["document","style-sheet","script","font","raw","svg-document","media","popup","ping","fetch","websocket","other"]},"action":{"type":"block"}}"#
        let sockets = #"{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}"#
        let trackers = TrackerList.contentRuleListJSON().dropFirst().dropLast()
        return "[" + nonImage + "," + sockets + (trackers.isEmpty ? "" : "," + trackers) + "]"
    }

    static let heightHandler = "ohHeight"
    static let quotesHandler = "ohQuotes"
    static let measureScript = """
    (function () {
      function post() {
        var root = document.getElementById('oh-root');
        if (!root) { return; }
        window.webkit.messageHandlers.\(heightHandler).postMessage(Math.ceil(root.getBoundingClientRect().height));
      }
      document.addEventListener('DOMContentLoaded', function () {
        post();
        var root = document.getElementById('oh-root');
        if (window.ResizeObserver && root) { new ResizeObserver(post).observe(root); }
      });
      window.addEventListener('load', post);
    })();
    """
    // Why: the renderer folds each quote and signature into its own details element; the phone shows one control
    // that opens or closes all of them, as the Mac does
    static let quoteControlScript = """
    (function () {
      var handler = window.webkit.messageHandlers.\(quotesHandler);
      var doc = document;
      var all = Document.prototype.querySelectorAll;
      var closest = Element.prototype.closest;
      doc.addEventListener('DOMContentLoaded', function () {
        var s = all.call(doc, 'details.oh-quoted > summary');
        for (var i = 1; i < s.length; i++) { s[i].style.display = 'none'; }
      });
      doc.addEventListener('click', function (e) {
        var t = e.target;
        var s = t && t.nodeType === 1 ? closest.call(t, 'details.oh-quoted > summary') : null;
        if (!s) { return; }
        e.preventDefault();
        handler.postMessage(1);
      }, true);
    })();
    """
    static func quotesScript(open: Bool) -> String {
        "(function(){var d=document.querySelectorAll('details.oh-quoted');for(var i=0;i<d.length;i++){d[i].open=\(open);}"
            + "return d.length;})();"
    }
    static let viewport = "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
    // Why: the quote control is a small centered dot row on the Mac; a finger needs a larger target
    static let phoneCSS = """
    details.oh-quoted > summary { font-size: 17px; line-height: 20px; padding: 12px 0; min-height: 20px; }
    """

    private(set) var ruleList: WKContentRuleList?
    private(set) var imagesRuleList: WKContentRuleList?
    private(set) var isPrepared = false
    private var preparing: Task<Void, Never>?

    func prepare() async {
        if isPrepared { return }
        if let preparing { return await preparing.value }
        let task = Task { @MainActor in
            self.ruleList = try? await Self.compile(Self.blockAllRemoteRules, identifier: Self.ruleListIdentifier)
            self.imagesRuleList = try? await Self.compile(Self.imagesOnlyRules, identifier: Self.imagesRuleListIdentifier)
            self.isPrepared = true
        }
        preparing = task
        await task.value
    }

    private static func compile(_ rules: String, identifier: String) async throws -> WKContentRuleList? {
        guard let store = WKContentRuleListStore.default() else { return nil }
        if let cached = try? await store.contentRuleList(forIdentifier: identifier) { return cached }
        return try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules)
    }

    /// The rules for `mode`; blocked when the images-only list did not compile.
    func rules(for mode: Mode) -> WKContentRuleList? {
        mode == .imagesAllowed ? (imagesRuleList ?? ruleList) : ruleList
    }

    func effectiveMode(imagesAllowed: Bool) -> Mode {
        imagesAllowed && imagesRuleList != nil && ruleList != nil ? .imagesAllowed : .blocked
    }

    // Why: nil when the rule list did not compile, so the caller shows text instead of unblocked HTML
    func configuration(mode: Mode, handler: any WKScriptMessageHandler,
                       inlineParts: PhoneInlinePartHandler) -> WKWebViewConfiguration? {
        guard let list = rules(for: mode) else { return nil }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.dataDetectorTypes = []
        config.allowsInlineMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.setURLSchemeHandler(inlineParts, forURLScheme: URLPolicy.inlinePartScheme)
        let content = config.userContentController
        content.add(list)
        content.addUserScript(WKUserScript(source: Self.measureScript, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true, in: .defaultClient))
        content.addUserScript(WKUserScript(source: Self.quoteControlScript, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true, in: .defaultClient))
        let weak = WeakScriptHandler(handler)
        content.add(weak, contentWorld: .defaultClient, name: Self.heightHandler)
        content.add(weak, contentWorld: .defaultClient, name: Self.quotesHandler)
        return config
    }

    // Why: page zoom keeps the layout width and clips lines; text-size-adjust scales the text and lets it wrap
    static func document(_ html: String, textScale: Int) -> String {
        let insert = viewport + "<style>html{-webkit-text-size-adjust:\(textScale)%;}" + phoneCSS + "</style>"
        let close = "</head>"
        guard let range = html.range(of: close, options: .caseInsensitive) else { return insert + html }
        return html.replacingCharacters(in: range, with: insert + close)
    }
}

@MainActor
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

struct MessageWebBody: View {
    let rendered: RenderedMessage
    let readerTextSize: Double
    var imagesAllowed = false
    var quotesExpanded = false
    var inlineParts: InlineImageSource?
    var register: (WKWebView) -> Void = { _ in }
    var unregister: (WKWebView) -> Void = { _ in }
    var toggleQuotes: () -> Void = {}
    let follow: (URL) -> Void
    @State private var height: CGFloat = 1
    @State private var ready = PhoneReaderWebKit.shared.isPrepared
    @State private var failed = false
    @Environment(\.touch) private var theme

    var body: some View {
        Group {
            if !ready {
                ProgressView().tint(theme.textSecondary).frame(maxWidth: .infinity, minHeight: 44)
            } else if failed || PhoneReaderWebKit.shared.ruleList == nil {
                Text(PlainTextExtractor.text(fromHTML: rendered.html))
                    .font(theme.body)
                    .foregroundStyle(theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let mode = PhoneReaderWebKit.shared.effectiveMode(imagesAllowed: imagesAllowed)
                MessageWebView(rendered: rendered, textScale: textScale, mode: mode, quotesExpanded: quotesExpanded,
                               inlineParts: inlineParts, height: $height, register: register,
                               unregister: unregister, toggleQuotes: toggleQuotes, follow: follow,
                               onFailed: { failed = true })
                    .id(mode)
                    .frame(height: max(height, 1))
            }
        }
        .onChange(of: rendered.contentHash) { failed = false }
        .task {
            await PhoneReaderWebKit.shared.prepare()
            ready = true
        }
    }

    private var textScale: Int {
        let body = UIFont.preferredFont(forTextStyle: .body).pointSize
        return Int((max(1, body / CGFloat(max(readerTextSize, 1))) * 100).rounded())
    }
}

struct MessageWebView: UIViewRepresentable {
    let rendered: RenderedMessage
    let textScale: Int
    let mode: PhoneReaderWebKit.Mode
    let quotesExpanded: Bool
    let inlineParts: InlineImageSource?
    @Binding var height: CGFloat
    let register: (WKWebView) -> Void
    let unregister: (WKWebView) -> Void
    let toggleQuotes: () -> Void
    let follow: (URL) -> Void
    var onFailed: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        let config = PhoneReaderWebKit.shared.configuration(mode: mode, handler: coordinator,
                                                            inlineParts: coordinator.inlineHandler)
            ?? WKWebViewConfiguration()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 1), configuration: config)
        view.navigationDelegate = coordinator
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.scrollView.bounces = false
        view.allowsLinkPreview = false
        view.allowsBackForwardNavigationGestures = false
        view.isFindInteractionEnabled = true
        register(view)
        coordinator.unregister = unregister
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.follow = follow
        coordinator.onToggleQuotes = toggleQuotes
        coordinator.inlineHandler.source = inlineParts
        coordinator.onFailed = onFailed
        let height = $height
        coordinator.onHeight = { value in
            Task { @MainActor in if abs(height.wrappedValue - value) > 0.5 { height.wrappedValue = value } }
        }
        coordinator.wantsQuotesExpanded = quotesExpanded
        if let document = coordinator.document(for: rendered, textScale: textScale) {
            coordinator.quotesApplied = nil
            view.loadHTMLString(document, baseURL: nil)
        } else {
            coordinator.applyQuotes(in: view)
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.navigationDelegate = nil
        let controller = view.configuration.userContentController
        controller.removeScriptMessageHandler(forName: PhoneReaderWebKit.heightHandler, contentWorld: .defaultClient)
        controller.removeScriptMessageHandler(forName: PhoneReaderWebKit.quotesHandler, contentWorld: .defaultClient)
        coordinator.unregister(view)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        struct LoadKey: Equatable {
            let hash: UInt64
            let scale: Int
        }

        // A message whose content process keeps ending is reloaded this many times, then the card shows text
        static let maxCrashReloads = 2

        var follow: (URL) -> Void = { _ in }
        var onHeight: (CGFloat) -> Void = { _ in }
        var onToggleQuotes: () -> Void = {}
        var wantsQuotesExpanded = false
        var quotesApplied: Bool?
        var didFinish = false
        let inlineHandler = PhoneInlinePartHandler()
        var unregister: (WKWebView) -> Void = { _ in }

        override init() { super.init() }
        var onFailed: () -> Void = {}
        private(set) var loadedKey: LoadKey?
        private(set) var rendered: RenderedMessage?
        private(set) var scale = 100
        private(set) var crashReloads = 0

        // Why: the content hash and scale decide a reload, so an update builds no document unless one is needed
        func document(for rendered: RenderedMessage, textScale: Int) -> String? {
            let key = LoadKey(hash: rendered.contentHash, scale: textScale)
            guard key != loadedKey else { return nil }
            loadedKey = key
            self.rendered = rendered
            scale = textScale
            crashReloads = 0
            return PhoneReaderWebKit.document(rendered.html, textScale: textScale)
        }

        // nil once the reload budget is spent; the first call past it reports the failure
        func documentAfterCrash() -> String? {
            guard let rendered else { return nil }
            crashReloads += 1
            if crashReloads <= Self.maxCrashReloads {
                return PhoneReaderWebKit.document(rendered.html, textScale: scale)
            }
            if crashReloads == Self.maxCrashReloads + 1 { onFailed() }
            return nil
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case PhoneReaderWebKit.heightHandler:
                guard let value = message.body as? NSNumber else { return }
                onHeight(ceil(CGFloat(truncating: value)))
            case PhoneReaderWebKit.quotesHandler:
                guard (message.body as? NSNumber)?.intValue == 1 else { return }
                onToggleQuotes()
            default:
                break
            }
        }

        func applyQuotes(in view: WKWebView) {
            guard didFinish, quotesApplied != wantsQuotesExpanded else { return }
            quotesApplied = wantsQuotesExpanded
            let script = PhoneReaderWebKit.quotesScript(open: wantsQuotesExpanded)
            Task { _ = try? await view.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            didFinish = true
            quotesApplied = false
            if wantsQuotesExpanded { applyQuotes(in: webView) }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            didFinish = false
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.navigationType == .linkActivated {
                follow(url)
                return .cancel
            }
            let initial = url.absoluteString == "about:blank" && action.targetFrame?.isMainFrame == true
            return initial && !action.shouldPerformDownload ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            response.canShowMIMEType ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.cancel(nil)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let document = documentAfterCrash() else { return }
            didFinish = false
            quotesApplied = nil
            webView.loadHTMLString(document, baseURL: nil)
        }
    }
}
