import AppKit
import MailActions

@MainActor
public final class MenuShortcutHints {
    private var observer: (any NSObjectProtocol)?
    private weak var center: NotificationCenter?
    private let source: @MainActor () -> [ActionDescriptor]

    public init(descriptors: [ActionDescriptor] = ActionCatalog.all) {
        source = { descriptors }
    }

    public init(source: @escaping @MainActor () -> [ActionDescriptor]) {
        self.source = source
    }

    private var hints: [String: String] { Self.hints(for: source()) }

    static func hints(for descriptors: [ActionDescriptor]) -> [String: String] {
        var hints: [String: String] = [:]
        for descriptor in descriptors where descriptor.appearsInMenu {
            let equivalent = descriptor.menuKeyEquivalent
            let keys = descriptor.defaultBindings.filter { $0 != equivalent }.map(\.description)
            guard !keys.isEmpty else { continue }
            hints[descriptor.title] = keys.joined(separator: ", ")
        }
        return hints
    }

    public func install(center: NotificationCenter = .default) {
        guard observer == nil else { return }
        self.center = center
        observer = center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let main = NSApp.mainMenu else { return }
                self.apply(to: main)
            }
        }
    }

    isolated deinit {
        if let observer { (center ?? .default).removeObserver(observer) }
    }

    public func apply(to menu: NSMenu) {
        apply(to: menu, hints: hints)
    }

    private func apply(to menu: NSMenu, hints: [String: String]) {
        let font: NSFont = menu.font ?? NSFont.menuFont(ofSize: 0)
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: font]
        var width: CGFloat = 0
        for item in menu.items where hints[item.title] != nil {
            width = max(width, (item.title as NSString).size(withAttributes: titleAttrs).width)
        }
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: width + 64)]
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
        let hintAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: font.pointSize), .paragraphStyle: style]
        for item in menu.items {
            if let submenu = item.submenu { apply(to: submenu, hints: hints) }
            guard let hint = hints[item.title], item.keyEquivalent.isEmpty else { continue }
            let targetString = item.title + "\t" + hint
            guard item.attributedTitle?.string != targetString else { continue }
            let title = NSMutableAttributedString(string: item.title, attributes: baseAttrs)
            title.append(NSAttributedString(string: "\t" + hint, attributes: hintAttrs))
            item.attributedTitle = title
        }
    }

    public func hint(for title: String) -> String? { hints[title] }
}
