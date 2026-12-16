import Foundation
import MailActions
import MailFeatures
import MailModel

/// Cached static catalog partitions and state-keyed resolution for the reader's toolbar items and More menu sections.
enum ReaderToolbarCatalog {
    struct Item: Equatable, Sendable, Identifiable {
        let id: ActionID
        let title: String
        let symbol: String?
        let isEnabled: Bool
        let help: String
        let isOn: Bool
        let shortcutHint: String?
    }

    struct Actions: Equatable, Sendable {
        let primary: [Item]
        let navigation: [Item]
        let more: [[Item]]

        static let empty = Actions(primary: [], navigation: [], more: [])

        var isEmpty: Bool { primary.isEmpty && navigation.isEmpty && more.isEmpty }

        func item(_ id: ActionID) -> Item? {
            if let match = primary.first(where: { $0.id == id }) { return match }
            if let match = navigation.first(where: { $0.id == id }) { return match }
            for section in more {
                if let match = section.first(where: { $0.id == id }) { return match }
            }
            return nil
        }
    }

    // Partition ActionCatalog.all once instead of scanning it on every toolbar evaluation.
    static let primaryDescriptors: [ActionDescriptor] = {
        let offered = ReaderActions.threadActions
        return ReaderToolbarActions.primaryIDs.compactMap { id in
            offered.first { $0.id == id } ?? ActionCatalog.descriptor(id)
        }
    }()

    static let navigationDescriptors: [ActionDescriptor] = ReaderActions.navigationActions

    static let moreMenuSections: [[ActionDescriptor]] = ReaderToolbarActions.moreMenuSections

    @MainActor
    static let shared = Cache()

    @MainActor
    final class Cache {
        private struct Key: Equatable {
            let routerID: ObjectIdentifier
            let context: ActionContext
            let isStarred: Bool
            let hasUnread: Bool
            let keymapRevision: Int
            let enabledModules: [FeatureModuleID]
            let presenterID: ObjectIdentifier?
            let presenterCapabilities: UInt8
            let paletteOpen: Bool
            let autoLabelsOn: Bool
            let hasList: Bool
            let hasCompose: Bool
            let canOpenSettings: Bool
            let hasPrinter: Bool
            let hasImportance: Bool
            let hasWaiting: Bool
            let hasCalendar: Bool
        }

        private static func capabilities(of presenter: (any ActionPresenting)?) -> UInt8 {
            guard let presenter else { return 0 }
            var bits: UInt8 = 0
            if presenter.canPresent(.labelPicker) { bits |= 1 << 0 }
            if presenter.canPresent(.snoozePicker) { bits |= 1 << 1 }
            if presenter.canPresent(.remindPicker) { bits |= 1 << 2 }
            if presenter.canPresent(.openURL) { bits |= 1 << 3 }
            if presenter.canPresent(.compose) { bits |= 1 << 4 }
            if presenter.canPresent(.palette) { bits |= 1 << 5 }
            return bits
        }

        private var lastKey: Key?
        private var lastActions: Actions = .empty
        private(set) var builds = 0

        init() {}

        func invalidate() {
            lastKey = nil
            lastActions = .empty
        }

        func actions(router: AppRouter, reader: ReaderModel) -> Actions {
            guard router.active != nil else { return .empty }
            let context = ReaderActions.context(host: router, thread: reader.thread, lastMessage: reader.messages.last?.id,
                                                isStarred: reader.isStarred)
            let registry = router.environment.actions
            let hasUnread = reader.messages.contains { $0.summary.isUnread }
            let key = Key(
                routerID: ObjectIdentifier(router),
                context: context,
                isStarred: reader.isStarred,
                hasUnread: hasUnread,
                keymapRevision: registry.keymapRevision,
                enabledModules: registry.enabledModules,
                presenterID: registry.presenter.map(ObjectIdentifier.init),
                presenterCapabilities: Self.capabilities(of: registry.presenter),
                paletteOpen: registry.palette.isOpen,
                autoLabelsOn: router.environment.autoLabels?.isOn == true,
                hasList: router.active?.list != nil,
                hasCompose: router.environment.composeIfStarted != nil,
                canOpenSettings: router.environment.settingsNavigator.canOpen,
                hasPrinter: registry.superhumanCore?.printer != nil,
                hasImportance: router.environment.importance != nil,
                hasWaiting: router.environment.waiting != nil,
                hasCalendar: router.environment.calendar != nil)
            if lastKey == key { return lastActions }
            let built = Self.build(router: router, registry: registry, context: context, isStarred: reader.isStarred,
                                   hasUnread: hasUnread)
            lastKey = key
            lastActions = built
            builds += 1
            return built
        }

        private static func build(router: AppRouter, registry: ActionRegistry, context: ActionContext,
                                  isStarred: Bool, hasUnread: Bool) -> Actions {
            func item(_ action: ActionDescriptor) -> Item? {
                let decided = ReaderActions.decide(action, registry: registry, host: router, context: context)
                guard decided != .hidden else { return nil }
                let descriptor = registry.descriptor(action.id) ?? action
                let title = ActionRules.title(for: descriptor, in: context)
                let availability = ReaderActions.availability(descriptor, decided: decided, title: title)
                let isOn = (action.id == .toggleStar && isStarred) || (action.id == .toggleRead && hasUnread)
                let symbol = isOn ? (ReaderActions.activeSymbol(for: action.id) ?? ReaderActions.symbol(for: action.id))
                    : ReaderActions.symbol(for: action.id)
                return Item(id: action.id, title: title, symbol: symbol, isEnabled: availability.isEnabled,
                            help: availability.help, isOn: isOn, shortcutHint: descriptor.shortcutHint)
            }
            return Actions(
                primary: ReaderToolbarCatalog.primaryDescriptors.compactMap(item),
                navigation: ReaderToolbarCatalog.navigationDescriptors.compactMap(item),
                more: ReaderToolbarCatalog.moreMenuSections.map { $0.compactMap(item) }.filter { !$0.isEmpty })
        }
    }
}
