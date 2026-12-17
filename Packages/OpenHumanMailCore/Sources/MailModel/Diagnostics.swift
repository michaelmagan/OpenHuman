import Foundation
import OpenHumanCore

public enum UnsubscribeInfo: Sendable, Hashable {
    case oneClick(host: String)
    case mailto(EmailAddress, subject: String?)
    case link(URL)
}

public struct DiagnosticsSnapshot: Sendable, Codable, Hashable {
    // A message or thread sync could not load. state: "held" (sync waits for it), "skipped" (retried later) or
    // "retired" (no longer retried)
    public struct SyncItemEntry: Sendable, Codable, Hashable {
        public var kind: String
        public var gmailID: String
        public var state: String
        public var errorCode: String
        public var attempts: Int
        public var firstFailedAt: Date
        public var lastFailedAt: Date
        public var retiredAt: Date?

        public init(kind: String, gmailID: String, state: String, errorCode: String, attempts: Int, firstFailedAt: Date,
                    lastFailedAt: Date, retiredAt: Date? = nil) {
            self.kind = kind
            self.gmailID = gmailID
            self.state = state
            self.errorCode = errorCode
            self.attempts = attempts
            self.firstFailedAt = firstFailedAt
            self.lastFailedAt = lastFailedAt
            self.retiredAt = retiredAt
        }
    }

    public struct AccountEntry: Sendable, Codable, Hashable {
        public var index: Int
        public var health: String
        public var connectivity: String
        public var lastSyncAt: Date?
        public var consecutiveFailures: Int
        public var threadCount: Int
        public var messageCount: Int
        public var draftCount: Int
        public var pendingOperations: Int
        public var failedOperations: Int
        // nil when sync has no failing item
        public var syncItems: [SyncItemEntry]?

        public init(index: Int, health: String, connectivity: String, lastSyncAt: Date? = nil,
                    consecutiveFailures: Int = 0, threadCount: Int, messageCount: Int, draftCount: Int,
                    pendingOperations: Int, failedOperations: Int, syncItems: [SyncItemEntry]? = nil) {
            self.index = index
            self.health = health
            self.connectivity = connectivity
            self.lastSyncAt = lastSyncAt
            self.consecutiveFailures = consecutiveFailures
            self.threadCount = threadCount
            self.messageCount = messageCount
            self.draftCount = draftCount
            self.pendingOperations = pendingOperations
            self.failedOperations = failedOperations
            self.syncItems = syncItems
        }
    }

    public struct OperationTally: Sendable, Codable, Hashable {
        public var kind: String
        public var status: String
        public var count: Int

        public init(kind: String, status: String, count: Int) {
            self.kind = kind
            self.status = status
            self.count = count
        }
    }

    public struct ErrorTally: Sendable, Codable, Hashable {
        public var code: String
        public var count: Int
        public var lastAt: Date?

        public init(code: String, count: Int, lastAt: Date? = nil) {
            self.code = code
            self.count = count
            self.lastAt = lastAt
        }
    }

    public var generatedAt: Date
    public var schemaVersion: Int?
    public var accounts: [AccountEntry]
    public var operations: [OperationTally]
    public var recentErrors: [ErrorTally]

    public init(generatedAt: Date, schemaVersion: Int? = nil, accounts: [AccountEntry],
                operations: [OperationTally] = [], recentErrors: [ErrorTally] = []) {
        self.generatedAt = generatedAt
        self.schemaVersion = schemaVersion
        self.accounts = accounts
        self.operations = operations
        self.recentErrors = recentErrors
    }
}
