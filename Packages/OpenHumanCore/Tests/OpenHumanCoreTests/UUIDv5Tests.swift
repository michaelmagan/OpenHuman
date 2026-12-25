import Foundation
import Testing
import OpenHumanCore

@Suite struct UUIDv5Tests {
    @Test func uuidV5MatchesTheRfcVector() {
        let dns = UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8")!
        #expect(UUIDv5.make(namespace: dns, name: "python.org").lowercased() == "886313e1-3b8a-5372-9b90-0c9aee199e5d")
    }
}
