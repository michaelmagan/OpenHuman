import Foundation
import MailActions
import MailFeatures
import MailModel
import Observation
#if DEBUG || OH_DEV_TOOLS
import MailFakes
#endif

#if DEBUG || OH_DEV_TOOLS
enum PhoneLaunchScreen: String, CaseIterable {
    case inbox, reader, swipe, done, compose, search, mailboxes, settings, remind, reminders
    case swipeRemind = "swipe-remind"
    case inboxReturned = "inbox-returned"
    case settingsGeneral = "settings-general"
    case settingsNotifications = "settings-notifications"
    case remindExisting = "remind-existing"
    case remindBulk = "remind-bulk"

    static let argument = "-OHScreen"

    static func current(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> PhoneLaunchScreen? {
        guard let index = arguments.firstIndex(of: argument), arguments.indices.contains(index + 1) else { return nil }
        return PhoneLaunchScreen(rawValue: arguments[index + 1])
    }
}

extension PhoneMail {
    func show(_ screen: PhoneLaunchScreen) async {
        isRendering = true
        await PhoneObservation.wait { [weak self] in
            guard let list = self?.list else { return false }
            return list.state != .loading && !list.rows.isEmpty
        }
        guard let rows = list?.rows, let first = rows.first?.id else { return }
        let conversation = rows.first { $0.messageCount > 1 }?.id ?? first
        switch screen {
        case .inbox:
            break
        case .reader:
            open(conversation)
        case .swipe:
            heldSwipe = HeldSwipe(thread: first, offset: -150)
        case .done:
            done(first)
        case .compose:
            open(conversation)
            reply(all: true)
        case .search:
            openSearch()
            search.text = "invoice"
        case .mailboxes:
            present(.mailboxes)
        case .settings:
            presentSettings()
        case .remind:
            askReminder(first)
        case .reminders:
            go(to: .system(.reminders))
        case .swipeRemind:
            heldSwipe = HeldSwipe(thread: first, offset: 150)
        case .inboxReturned:
            await seedReminderRows(rows.map(\.id))
        case .settingsGeneral:
            presentSettings(page: .general)
        case .settingsNotifications:
            presentSettings(page: .notifications)
        case .remindExisting:
            if let reminded = rows.first(where: { ThreadRowFormatting.reminderDue($0) != nil })?.id {
                askReminder(reminded)
            } else if let reminded = await firstReminder() {
                askReminder(reminded)
            }
        case .remindBulk:
            let keys = Array(rows.prefix(3).map(\.id))
            beginSelecting(with: first)
            for key in keys.dropFirst() where !isChecked(key) { toggleCheck(key) }
            runTriage(.remind, on: checkedKeys, source: .toolbar)
        }
    }

    /// Fires a reminder on the top conversation and sets one on the next, kept in the Inbox, so the list shows the
    /// "Reminder" chip and the bell mark. Sample mail only.
    private func seedReminderRows(_ keys: [ThreadKey]) async {
        guard keys.count >= 2, let store = environment.data as? FakeMailStore else { return }
        let now = Date()
        let due = now.addingTimeInterval(60)
        _ = try? await store.apply(.setReminder(keys[0], dueAt: due, kind: .always))
        _ = store.runSchedulers(now: due.addingTimeInterval(1))
        _ = try? await store.apply(.setReminder(keys[1], dueAt: now.addingTimeInterval(86_400), kind: .always))
        _ = try? await store.apply(.moveToInbox([keys[1]]))
    }

    /// The first conversation in Reminders that has a reminder time.
    private func firstReminder() async -> ThreadKey? {
        go(to: .system(.reminders))
        await PhoneObservation.wait { [weak self] in
            guard let list = self?.list, list.location == .system(.reminders) else { return false }
            return list.state != .loading && !list.rows.isEmpty
        }
        return list?.rows.first { ThreadRowFormatting.reminderDue($0) != nil }?.id
    }
}
#endif

@MainActor
enum PhoneObservation {
    static func wait(for condition: @escaping @MainActor () -> Bool) async {
        while !condition() {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = Once(continuation)
                withObservationTracking { _ = condition() } onChange: { once.resume() }
                if condition() { once.resume() }
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private var continuation: CheckedContinuation<Void, Never>?
        private let lock = NSLock()

        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }

        func resume() {
            let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { continuation = nil }
                return continuation
            }
            pending?.resume()
        }
    }
}
