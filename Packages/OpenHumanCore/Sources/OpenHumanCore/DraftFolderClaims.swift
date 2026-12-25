import Foundation
import Synchronization

/// The folders under `Drafts/` that a composer in this process still uses.
///
/// A composer stages files under its own id before its draft is first stored, and keeps copies there while it holds
/// typing, so no draft row points at them yet. The sweep of unused draft folders leaves every claimed folder alone.
/// Only this process's composers are known here.
public final class DraftFolderClaims: Sendable {
    public static let shared = DraftFolderClaims()

    private let counts = Mutex<[String: Int]>([:])

    public init() {}

    /// A composer uses `folder`. Each call needs one matching `release`.
    public func claim(_ folder: String) {
        counts.withLock { $0[folder, default: 0] += 1 }
    }

    public func release(_ folder: String) {
        counts.withLock { counts in
            guard let count = counts[folder] else { return }
            counts[folder] = count > 1 ? count - 1 : nil
        }
    }

    public var claimed: Set<String> {
        counts.withLock { Set($0.keys) }
    }
}
