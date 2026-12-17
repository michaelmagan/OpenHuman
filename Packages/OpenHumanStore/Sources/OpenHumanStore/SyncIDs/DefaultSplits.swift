import Foundation
import OpenHumanCore

/// The splits every new account starts with. Their sync id comes from the account address and the kind of split, so
/// every device that adds the same account names them the same way and they never show up twice.
public enum DefaultSplits {
    public enum Kind: String, CaseIterable, Sendable {
        case important
        case calendar
    }

    public struct Seed: Sendable, Hashable {
        public let kind: Kind
        public let name: String
        public let position: Int
        public let rule: SplitRule
        /// True for the split that holds what is important
        public let isImportanceSplit: Bool

        public var ruleText: String { rule.canonicalText }
    }

    public static let seeds: [Seed] = [
        Seed(kind: .important, name: "Important", position: 0, rule: .isImportant, isImportanceSplit: true),
        Seed(kind: .calendar, name: "Calendar", position: 1, rule: .isEvent, isImportanceSplit: false),
    ]

    public static func seed(_ kind: Kind) -> Seed {
        seeds.first { $0.kind == kind } ?? seeds[0]
    }

    private static let namespace = UUID(uuidString: "5d8e1f3a-7c2b-4e96-a0d4-93b6c1e8f257")!

    /// UUIDv5 over the lowercased account address and the kind
    public static func syncID(accountEmail: String, kind: Kind) -> String {
        ReminderIdentity.uuidV5(namespace: namespace,
                                name: ["default-split", accountEmail.lowercased(), kind.rawValue].joined(separator: "\u{1F}"))
    }

    /// The kind of default split a sync id names for this account, or nil for any other split
    public static func kind(ofSyncID syncID: String, accountEmail: String) -> Kind? {
        Kind.allCases.first { self.syncID(accountEmail: accountEmail, kind: $0) == syncID }
    }
}
