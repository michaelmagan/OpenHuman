import Foundation
import MailModel
import Observation

@MainActor @Observable
public final class UndoCoordinator {
    public struct Entry: Identifiable {
        public let id: UUID
        public var title: LocalizedStringResource
        public var token: UndoToken
        public var expiresAt: Date?
        public var threads: [ThreadKey]
        public var undoer: (any MailUndoing)?
        public var reopens: Reopen?
        public var secondary: NoticeCenter.Choice?

        public struct Reopen: Sendable, Equatable {
            public var thread: ThreadKey
            public var shown: ThreadKey?

            public init(thread: ThreadKey, shown: ThreadKey?) {
                self.thread = thread
                self.shown = shown
            }
        }

        public init(id: UUID = UUID(), title: LocalizedStringResource, token: UndoToken, expiresAt: Date? = nil,
                    threads: [ThreadKey] = [], undoer: (any MailUndoing)? = nil, reopens: Reopen? = nil,
                    secondary: NoticeCenter.Choice? = nil) {
            self.id = id
            self.title = title
            self.token = token
            self.expiresAt = expiresAt
            self.threads = threads
            self.undoer = undoer
            self.reopens = reopens
            self.secondary = secondary
        }
    }

    public static let maxEntries = 20

    public private(set) var stack: [Entry] = []
    public private(set) var redoStack: [Entry] = []
    public private(set) var isWorking = false
    @ObservationIgnored public var onUndone: (@MainActor (Entry) -> Void)?

    @ObservationIgnored private let commands: any MailUndoing
    @ObservationIgnored private let notices: NoticeCenter?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var toastIDs: [Entry.ID: Toast.ID] = [:]
    @ObservationIgnored private var unsettled: [Entry.ID: [CheckedContinuation<Void, Never>]] = [:]

    public init(commands: any MailUndoing, notices: NoticeCenter?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.commands = commands
        self.notices = notices
        self.now = now
    }

    /// When an undo window of `seconds` opened now ends, on this coordinator's clock. Entries with a window take their
    /// `expiresAt` from here, so a test clock decides when they expire.
    public func deadline(after seconds: TimeInterval) -> Date { now().addingTimeInterval(seconds) }

    public var canUndo: Bool { !isWorking && stack.contains { isLive($0) } }
    public var canRedo: Bool { !isWorking && !redoStack.isEmpty }

    /// Records `entry`. With `showsToast` false its toast waits for `showToast`; ⌘Z can undo it meanwhile.
    public func push(_ entry: Entry, showsToast: Bool = true) {
        redoStack.removeAll()
        record(entry, showsToast: showsToast)
    }

    /// Shows the toast of an entry pushed without one, if it is still undoable and its toast is not up yet.
    public func showToast(_ id: Entry.ID) {
        guard toastIDs[id] == nil, let entry = stack.first(where: { $0.id == id }), isLive(entry) else { return }
        postToast(entry)
    }

    @discardableResult
    public func perform(_ title: LocalizedStringResource, threads: [ThreadKey] = [], via undoer: (any MailUndoing)? = nil,
                        reopens: Entry.Reopen? = nil, expiresAt: Date? = nil,
                        _ command: () async throws -> UndoToken) async throws -> Entry {
        var entry = Entry(title: title, token: UndoToken(payload: Data(), changesNothing: true), expiresAt: expiresAt,
                          threads: threads, undoer: undoer, reopens: reopens)
        unsettled[entry.id] = []
        push(entry)
        defer { settle(entry.id) }
        do {
            entry.token = try await command()
        } catch {
            discard(entry.id)
            throw error
        }
        if entry.token.changesNothing {
            discard(entry.id)
        } else if let index = stack.firstIndex(where: { $0.id == entry.id }) {
            stack[index].token = entry.token
        }
        return entry
    }

    public func discard(_ id: Entry.ID) {
        stack.removeAll { $0.id == id }
        if let toast = toastIDs.removeValue(forKey: id) { notices?.dismiss(toast) }
    }

    /// Changes an entry's title, and its toast's text while the toast is up.
    public func retitle(_ id: Entry.ID, _ title: LocalizedStringResource) {
        guard let index = stack.firstIndex(where: { $0.id == id }) else { return }
        stack[index].title = title
        if let toast = toastIDs[id] { notices?.update(toast, message: String(localized: title)) }
    }

    public var nextUndo: Entry? { stack.last { isLive($0) } }

    public func undoLast() async {
        guard !isWorking else { return }
        stack.removeAll { !isLive($0) }
        guard let entry = stack.last else { return }
        await undo(entryID: entry.id)
    }

    public func undo(entryID: Entry.ID) async {
        guard !isWorking else { return }
        if unsettled[entryID] != nil { await withCheckedContinuation { unsettled[entryID, default: []].append($0) } }
        guard !isWorking, let entry = stack.first(where: { $0.id == entryID }), isLive(entry) else { return }
        await undo(entry)
    }

    private func settle(_ id: Entry.ID) {
        for waiting in unsettled.removeValue(forKey: id) ?? [] { waiting.resume() }
    }

    public func redoLast() async {
        guard !isWorking, let entry = redoStack.popLast() else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            if let token = try await (entry.undoer ?? commands).undo(entry.token) {
                record(Entry(title: entry.title, token: token, threads: entry.threads, undoer: entry.undoer))
            }
        } catch {
            redoStack.append(entry)
            notices?.post(String(localized: "Couldn't redo"), style: .error)
        }
    }

    private func undo(_ entry: Entry) async {
        isWorking = true
        defer { isWorking = false }
        stack.removeAll { $0.id == entry.id }
        if let toast = toastIDs.removeValue(forKey: entry.id) { notices?.dismiss(toast) }
        do {
            if let redo = try await (entry.undoer ?? commands).undo(entry.token) {
                redoStack.append(Entry(title: entry.title, token: redo, threads: entry.threads, undoer: entry.undoer))
            }
            onUndone?(entry)
        } catch {
            stack.append(entry)
            notices?.post(String(localized: "Couldn't undo \(String(localized: entry.title))"), style: .error)
        }
    }

    private func record(_ entry: Entry, showsToast: Bool = true) {
        stack.append(entry)
        if stack.count > Self.maxEntries {
            let dropped = stack.removeFirst()
            toastIDs[dropped.id] = nil
        }
        if showsToast { postToast(entry) }
    }

    private func postToast(_ entry: Entry) {
        guard let notices else { return }
        let id = entry.id
        toastIDs[id] = notices.post(String(localized: entry.title), style: .undo,
                                    actionTitle: String(localized: "Undo"), shortcut: "⌘Z",
                                    duration: toastDuration(entry), holdsWindow: entry.expiresAt != nil,
                                    secondary: entry.secondary) { [weak self] in
            await self?.undo(entryID: id)
        }
    }

    private func toastDuration(_ entry: Entry) -> Duration {
        guard let expiresAt = entry.expiresAt else { return NoticeCenter.toastDuration }
        return .milliseconds(Int((max(0, expiresAt.timeIntervalSince(now())) * 1000).rounded()))
    }

    private func isLive(_ entry: Entry) -> Bool {
        entry.expiresAt.map { $0 > now() } ?? true
    }
}
