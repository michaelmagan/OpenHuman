import Foundation
import MailModel
import OpenHumanCore

@MainActor
final class MailboxBadgeCounts {
    typealias Token = Int

    private struct Subscription {
        let identity: UInt64
        let task: Task<Void, Never>
    }

    private let data: any MailDataSource
    private var accountsTask: Task<Void, Never>?
    private var accountsIdentity: UInt64 = 0
    private var subscriptions: [AccountID: Subscription] = [:]
    private var accountIDs: Set<AccountID> = []
    private var observers: [(token: Token, changed: @MainActor () -> Void)] = []
    private var nextToken: Token = 0
    private var nextIdentity: UInt64 = 0

    private(set) var counts: [AccountID: MailboxCountsInfo] = [:]
    private(set) var hasAccounts = false

    init(data: any MailDataSource) {
        self.data = data
    }

    isolated deinit {
        accountsTask?.cancel()
        for subscription in subscriptions.values { subscription.task.cancel() }
    }

    var isRunning: Bool { accountsTask != nil }
    var observerCount: Int { observers.count }

    func addObserver(_ changed: @escaping @MainActor () -> Void) -> Token {
        let token = nextToken
        nextToken += 1
        observers.append((token: token, changed: changed))
        if accountsTask == nil { begin() }
        return token
    }

    func removeObserver(_ token: Token) {
        guard let index = observers.firstIndex(where: { $0.token == token }) else { return }
        observers.remove(at: index)
        if observers.isEmpty { end() }
    }

    private func makeIdentity() -> UInt64 {
        nextIdentity &+= 1
        return nextIdentity
    }

    private func begin() {
        let identity = makeIdentity()
        accountsIdentity = identity
        let data = self.data
        accountsTask = Task { [weak self] in
            do {
                for try await accounts in data.accounts() {
                    guard !Task.isCancelled, let self, self.accountsIdentity == identity else { return }
                    self.follow(accounts.map(\.id))
                }
            } catch {}
        }
    }

    private func end() {
        accountsIdentity = makeIdentity()
        accountsTask?.cancel()
        accountsTask = nil
        let ending = subscriptions
        subscriptions = [:]
        for subscription in ending.values { subscription.task.cancel() }
        accountIDs = []
        counts = [:]
        hasAccounts = false
    }

    private func follow(_ ids: [AccountID]) {
        let wanted = Set(ids)
        let isFirst = !hasAccounts
        guard isFirst || wanted != accountIDs else { return }
        hasAccounts = true
        accountIDs = wanted
        for (id, subscription) in subscriptions where !wanted.contains(id) {
            subscriptions[id] = nil
            subscription.task.cancel()
            counts[id] = nil
        }
        for id in ids where subscriptions[id] == nil {
            subscribe(id)
        }
        notify()
    }

    private func subscribe(_ id: AccountID) {
        let identity = makeIdentity()
        let data = self.data
        let task = Task { [weak self] in
            do {
                for try await value in data.counts(id) {
                    guard !Task.isCancelled, let self, self.subscriptions[id]?.identity == identity else { return }
                    self.accept(value, for: id)
                }
            } catch {}
        }
        subscriptions[id] = Subscription(identity: identity, task: task)
    }

    private func accept(_ value: MailboxCountsInfo, for id: AccountID) {
        guard counts[id] != value else { return }
        counts[id] = value
        notify()
    }

    private func notify() {
        for observer in observers where observers.contains(where: { $0.token == observer.token }) {
            observer.changed()
        }
    }
}
