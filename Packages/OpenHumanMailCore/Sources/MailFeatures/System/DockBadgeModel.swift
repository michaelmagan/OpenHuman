import Foundation
import MailModel
import OpenHumanCore

@MainActor
public final class DockBadgeModel {
    public static let defaultInterval: Duration = .seconds(1)

    let countSource: MailboxBadgeCounts
    private let badge: any DockBadging
    private let preferences: SystemPreferences
    private let source: (@MainActor () -> DockBadgeSource)?
    private let accountFilter: (@MainActor () -> Set<AccountID>?)?
    private let interval: Duration
    private var countObserver: MailboxBadgeCounts.Token?
    private var observer: UUID?
    private var timer: Task<Void, Never>?
    private var dirty = false
    public private(set) var label = ""

    public convenience init(data: any MailDataSource, badge: any DockBadging, preferences: SystemPreferences,
                            interval: Duration = DockBadgeModel.defaultInterval,
                            source: (@MainActor () -> DockBadgeSource)? = nil,
                            accountFilter: (@MainActor () -> Set<AccountID>?)? = nil) {
        self.init(counts: MailboxBadgeCounts(data: data), badge: badge, preferences: preferences, interval: interval,
                  source: source, accountFilter: accountFilter)
    }

    init(counts: MailboxBadgeCounts, badge: any DockBadging, preferences: SystemPreferences,
         interval: Duration = DockBadgeModel.defaultInterval, source: (@MainActor () -> DockBadgeSource)? = nil,
         accountFilter: (@MainActor () -> Set<AccountID>?)? = nil) {
        countSource = counts
        self.badge = badge
        self.preferences = preferences
        self.source = source
        self.accountFilter = accountFilter
        self.interval = interval
    }

    isolated deinit {
        timer?.cancel()
        if let countObserver { countSource.removeObserver(countObserver) }
        if let observer { preferences.removeObserver(observer) }
    }

    public func start() {
        guard countObserver == nil else { return }
        observer = preferences.addObserver { [weak self] in self?.changed() }
        countObserver = countSource.addObserver { [weak self] in self?.changed() }
        if countSource.hasAccounts { changed() }
    }

    public func stop() {
        if let countObserver { countSource.removeObserver(countObserver) }
        countObserver = nil
        timer?.cancel()
        timer = nil
        dirty = false
        if let observer { preferences.removeObserver(observer) }
        observer = nil
        apply("")
    }

    public var total: Int {
        guard countObserver != nil else { return 0 }
        let mode = source?() ?? preferences.dockBadge
        if mode == .off { return 0 }
        let only = accountFilter?()
        var sum = 0
        for (id, value) in countSource.counts where only?.contains(id) ?? true {
            sum += mode == .important ? (value.importantUnread ?? 0) : value.inboxUnread
        }
        return sum
    }

    public func refresh() {
        guard countObserver != nil else { return }
        changed()
    }

    public static func text(for total: Int) -> String {
        total <= 0 ? "" : (total > 999 ? "999+" : String(total))
    }

    private func changed() {
        guard countObserver != nil else { return }
        if timer != nil {
            dirty = true
            return
        }
        apply(Self.text(for: total))
        let interval = self.interval
        timer = Task { [weak self] in
            while true {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                if self.dirty {
                    self.dirty = false
                    self.apply(Self.text(for: self.total))
                } else {
                    self.timer = nil
                    return
                }
            }
        }
    }

    private func apply(_ text: String) {
        guard text != label else { return }
        label = text
        badge.setBadge(text)
    }
}
