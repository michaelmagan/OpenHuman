import Foundation
import GRDB
import OpenHumanCore

// What a send operation has done in Gmail. It is kept in the operation's payload, so a retry, a relaunch or a
// requeue after a crash knows whether a drafts.send may already have reached Gmail and which draft versions are its own.
public struct SendProgress: Hashable, Sendable {
    // When the last drafts.send that may have reached Gmail was issued; nil while none was
    public var issuedAt: Date?
    // drafts.send calls issued so far
    public var sends: Int
    // The sent copy Gmail answered with or that was found; recording the send may still have failed
    public var sentMessageID: String?
    // Gmail message ids of the draft versions this send wrote
    public var wroteMessageIDs: [String]
    // Date headers, in whole seconds since 1970, of the draft versions this send uploaded. Each is recorded before
    // its upload, so a version whose answer was lost is still known as this send's own.
    public var wroteDates: [Int64]
    // Message-IDs and Gmail message ids a sent copy of this draft may carry: those of an earlier Gmail draft of it, of
    // earlier sends of it, and of this send's own drafts.send. They are looked for in Gmail before sending.
    public var priorMessageIDs: [String]
    public var priorGmailMessageIDs: [String]
    // The user sent again after the Gmail draft was found gone: once no sent copy is found, the Gmail draft may be
    // created again from the text kept here
    public var recreateGoneDraft: Bool
    // Looks that found the Gmail draft gone after a send and no sent copy. Counted apart from the op's attempts,
    // which also count sends that timed out.
    public var emptyLooks: Int
    // A digest of the content this send sends, recorded when it is queued
    public var contentDigest: String?
    // Digests of the versions earlier sends of this draft may have delivered; "" for a send that recorded none
    public var priorSentDigests: [String]
    // The sent copy Gmail confirmed for an earlier send of this draft whose recording failed
    public var priorSentMessageID: String?
    // When this send's sent copy became known; recording it here is retried for a while from then
    public var sentKnownAt: Date?
    // The latest time the Gmail draft was known to exist. A copy sent from another Gmail client is dated after it.
    public var draftSeenAt: Date?
    // The Gmail draft was gone and is created again for this send: before sending, a message sent in its thread with
    // its subject and recipients is taken as a copy sent from another client
    public var checkSentElsewhere: Bool
    // The user sent again after being told such a copy may already have been sent
    public var sentElsewhereConfirmed: Bool
    // Where that copy is looked for: the threads of the Gmail drafts that were gone (`GoneDraftCheck`). Empty: the
    // draft's own thread
    public var elsewhereThreadIDs: [String]
    // A gone Gmail draft's thread was never known, so the copy cannot be looked for and the send is held
    public var elsewhereThreadUnknown: Bool

    public init(issuedAt: Date? = nil, sends: Int = 0, sentMessageID: String? = nil, wroteMessageIDs: [String] = [], wroteDates: [Int64] = [],
                priorMessageIDs: [String] = [], priorGmailMessageIDs: [String] = [], recreateGoneDraft: Bool = false,
                emptyLooks: Int = 0, contentDigest: String? = nil, priorSentDigests: [String] = [],
                priorSentMessageID: String? = nil, sentKnownAt: Date? = nil, draftSeenAt: Date? = nil,
                checkSentElsewhere: Bool = false, sentElsewhereConfirmed: Bool = false,
                elsewhereThreadIDs: [String] = [], elsewhereThreadUnknown: Bool = false) {
        self.issuedAt = issuedAt
        self.sends = sends
        self.sentMessageID = sentMessageID
        self.wroteMessageIDs = wroteMessageIDs
        self.wroteDates = wroteDates
        self.priorMessageIDs = priorMessageIDs
        self.priorGmailMessageIDs = priorGmailMessageIDs
        self.recreateGoneDraft = recreateGoneDraft
        self.emptyLooks = emptyLooks
        self.contentDigest = contentDigest
        self.priorSentDigests = priorSentDigests
        self.priorSentMessageID = priorSentMessageID
        self.sentKnownAt = sentKnownAt
        self.draftSeenAt = draftSeenAt
        self.checkSentElsewhere = checkSentElsewhere
        self.sentElsewhereConfirmed = sentElsewhereConfirmed
        self.elsewhereThreadIDs = elsewhereThreadIDs
        self.elsewhereThreadUnknown = elsewhereThreadUnknown
    }

    // A drafts.send of this op may have reached Gmail, or Gmail confirmed one
    public var mayHaveSent: Bool { issuedAt != nil || sends > 0 || sentMessageID != nil }

    // An earlier send of this draft may have delivered content other than what this send sends
    public var earlierVersionMayHaveGone: Bool { priorSentDigests.contains { $0 != contentDigest } }

    // Before sending, a copy sent from another Gmail client is looked for by thread, subject and recipients
    public var looksForSentElsewhere: Bool { (recreateGoneDraft || checkSentElsewhere) && !sentElsewhereConfirmed }

    // Why: the Gmail copies were gone and the draft is created again, maybe in a new thread. The copy sent from another
    // client is looked for in the gone copies' threads, dated after the earliest of them was last known to exist; the
    // time the new copy was seen says nothing about it
    public mutating func lookForSentElsewhere(_ check: GoneDraftCheck) {
        checkSentElsewhere = true
        elsewhereThreadIDs = check.threadIDs.map(\.rawValue)
        elsewhereThreadUnknown = check.threadUnknown
        draftSeenAt = check.earliestSeen
    }

    // Keeps the later of the two times
    public mutating func noteDraftSeen(at date: Date?) {
        guard let date else { return }
        if let seen = draftSeenAt, seen >= date { return }
        draftSeenAt = date
    }
}

extension SendProgress {
    static let payloadKey = "send"

    init(json: Any?) {
        let d = json as? [String: Any] ?? [:]
        self.init(issuedAt: (d["issuedAt"] as? NSNumber).map { MailStore.storeDate(millis: $0.int64Value) },
                  sends: (d["sends"] as? NSNumber)?.intValue ?? 0,
                  sentMessageID: d["sentMessageID"] as? String,
                  wroteMessageIDs: d["wroteMessageIDs"] as? [String] ?? [],
                  wroteDates: (d["wroteDates"] as? [NSNumber])?.map(\.int64Value) ?? [],
                  priorMessageIDs: d["priorMessageIDs"] as? [String] ?? [],
                  priorGmailMessageIDs: d["priorGmailMessageIDs"] as? [String] ?? [],
                  recreateGoneDraft: (d["recreateGoneDraft"] as? Bool) ?? false,
                  emptyLooks: (d["emptyLooks"] as? NSNumber)?.intValue ?? 0,
                  contentDigest: d["contentDigest"] as? String,
                  priorSentDigests: d["priorSentDigests"] as? [String] ?? [],
                  priorSentMessageID: d["priorSentMessageID"] as? String,
                  sentKnownAt: (d["sentKnownAt"] as? NSNumber).map { MailStore.storeDate(millis: $0.int64Value) },
                  draftSeenAt: (d["draftSeenAt"] as? NSNumber).map { MailStore.storeDate(millis: $0.int64Value) },
                  checkSentElsewhere: (d["checkSentElsewhere"] as? Bool) ?? false,
                  sentElsewhereConfirmed: (d["sentElsewhereConfirmed"] as? Bool) ?? false,
                  elsewhereThreadIDs: d["elsewhereThreadIDs"] as? [String] ?? [],
                  elsewhereThreadUnknown: (d["elsewhereThreadUnknown"] as? Bool) ?? false)
    }

    var json: [String: Any] {
        var d: [String: Any] = ["sends": sends]
        if let issuedAt { d["issuedAt"] = MailStore.storeMillis(issuedAt) }
        if let sentMessageID { d["sentMessageID"] = sentMessageID }
        if !wroteMessageIDs.isEmpty { d["wroteMessageIDs"] = wroteMessageIDs }
        if !wroteDates.isEmpty { d["wroteDates"] = wroteDates }
        if !priorMessageIDs.isEmpty { d["priorMessageIDs"] = priorMessageIDs }
        if !priorGmailMessageIDs.isEmpty { d["priorGmailMessageIDs"] = priorGmailMessageIDs }
        if recreateGoneDraft { d["recreateGoneDraft"] = true }
        if emptyLooks > 0 { d["emptyLooks"] = emptyLooks }
        if let contentDigest { d["contentDigest"] = contentDigest }
        if !priorSentDigests.isEmpty { d["priorSentDigests"] = priorSentDigests }
        if let priorSentMessageID { d["priorSentMessageID"] = priorSentMessageID }
        if let sentKnownAt { d["sentKnownAt"] = MailStore.storeMillis(sentKnownAt) }
        if let draftSeenAt { d["draftSeenAt"] = MailStore.storeMillis(draftSeenAt) }
        if checkSentElsewhere { d["checkSentElsewhere"] = true }
        if sentElsewhereConfirmed { d["sentElsewhereConfirmed"] = true }
        if !elsewhereThreadIDs.isEmpty { d["elsewhereThreadIDs"] = elsewhereThreadIDs }
        if elsewhereThreadUnknown { d["elsewhereThreadUnknown"] = true }
        return d
    }
}

extension MailStore {
    // Why: tells whether the user changed the draft between two sends. FNV-1a over the content's JSON with sorted
    // keys is stable across launches; it guards against a mix-up, not an attacker.
    public static func contentDigest(_ content: DraftContent) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(DraftRow.normalized(content))) ?? Data()
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    public func sendProgress(_ op: OperationID) throws -> SendProgress {
        try read { db in try Self.sendProgress(op.rawValue, in: db) }
    }

    // Changes the progress stored with a send operation and returns it; the change is made in one transaction
    @discardableResult
    public func updateSendProgress(_ op: OperationID, _ change: (inout SendProgress) -> Void) throws -> SendProgress {
        try write { db in
            var progress = try Self.sendProgress(op.rawValue, in: db)
            change(&progress)
            try Self.storeSendProgress(progress, op: op.rawValue, in: db)
            return progress
        }
    }

    static func sendProgress(_ op: Int64, in db: Database) throws -> SendProgress {
        SendProgress(json: try payloadObject(op, in: db)[SendProgress.payloadKey])
    }

    // Why: the payload's other keys stay as they are; OperationPayloadCodec ignores this one
    static func storeSendProgress(_ progress: SendProgress, op: Int64, in db: Database) throws {
        var object = try payloadObject(op, in: db)
        object[SendProgress.payloadKey] = progress.json
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try db.execute(sql: """
            UPDATE pending_operations SET payload_json = ?, updated_at = ? WHERE op_id = ? AND kind = 'send_draft'
            """, arguments: [String(decoding: data, as: UTF8.self), nowMillis(), op])
    }

    private static func payloadObject(_ op: Int64, in db: Database) throws -> [String: Any] {
        guard let json = try String.fetchOne(db, sql: """
            SELECT payload_json FROM pending_operations WHERE op_id = ? AND kind = 'send_draft'
            """, arguments: [op]) else {
            throw StoreError.notFound("send operation \(op)")
        }
        guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw StoreError.integrity("pending_operations.payload_json is not a JSON object for send_draft")
        }
        return object
    }
}
