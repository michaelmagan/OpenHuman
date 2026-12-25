import Foundation
import Testing
@testable import OpenHumanStore

// These ids are already stored in iCloud by earlier builds; a changed value would duplicate every default split and
// every importance rule. The expected strings were computed independently (UUIDv5, SHA-1) from the original inputs.
@Suite struct SyncIDGoldenValueTests {
    @Test func defaultSplitIdsNeverChange() {
        #expect(DefaultSplits.syncID(accountEmail: "Me@Example.com", kind: .important) == "6BD30886-C850-5E25-8D3F-1669BC5FDA2C")
        #expect(DefaultSplits.syncID(accountEmail: "me@example.com", kind: .calendar) == "DCA5CAA5-6593-5F11-BA72-0C64BA8A8137")
    }

    @Test func importanceRuleIdsNeverChange() {
        #expect(ImportanceRuleSyncID.make(accountEmail: "Me@Example.com", kind: "sender", value: "boss@acme.com",
                                          effect: "important", splitSyncID: nil, source: "user")
                == "70210C37-7A1A-5635-B94C-1286432446A4")
        #expect(ImportanceRuleSyncID.make(accountEmail: nil, kind: "domain", value: "acme.com",
                                          effect: "never_important", splitSyncID: nil, source: "ai")
                == "015F7DA6-4121-5449-A458-C8EEAB43C7FE")
        #expect(ImportanceRuleSyncID.make(accountEmail: "Me@Example.com", kind: "sender", value: "dana@acme.com",
                                          effect: "exempt_from_split",
                                          splitSyncID: "DCA5CAA5-6593-5F11-BA72-0C64BA8A8137", source: "user")
                == "0B233BF1-35A1-509C-B13B-2C4ED9FB4C76")
    }
}
