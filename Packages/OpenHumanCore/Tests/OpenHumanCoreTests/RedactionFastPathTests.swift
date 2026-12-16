import Testing
@testable import OpenHumanCore

@Suite struct RedactionFastPathTests {
    static let samples: [String] = [
        "",
        "account_id=3 threads=50",
        "sync finished in 120 ms",
        "token ya29.a0AfH6SMBx-y_z end",
        "refresh=1//0gAbC-dEf_123 ok",
        "Authorization: Bearer abc.def",
        "Bearer abc.def for me@example.com",
        "ya29. alone",
        "1// ",
        "Bearer ",
        "ya29",
        "1/",
        "Beare r abc",
        "bearer abc.def",
        "ya29.ya29.abc",
        "x1//abc and 1//def",
        "path users/dana%40example.org/messages",
        "two a@x.example,b@y.example",
        "Ünïcödé 🙂 ya29.abc 🙂",
        "e\u{301} 1//tok\u{301}en",
        "1\u{301}//abc",
        "Bearer\u{301} abc",
        "Bearer \u{301}abc",
        "ya29.\u{301}abc",
        "🙂Bearer abc",
        "日本語 Bearer 令牌",
    ]

    @Test(arguments: samples)
    func theFastPathMatchesTheFullScan(_ text: String) {
        #expect(Log.redact(text) == Log.redactingAddresses(Log.redactingTokens(text)))
        if !Log.containsTokenPrefix(text) {
            #expect(Log.redactingTokens(text) == text, "text without a prefix has nothing to redact")
        }
    }

    @Test func prefixDetection() {
        #expect(!Log.containsTokenPrefix("account_id=3 threads=50"))
        #expect(!Log.containsTokenPrefix("bearer lowercase"))
        #expect(!Log.containsTokenPrefix("ya29"))
        #expect(Log.containsTokenPrefix("x ya29."))
        #expect(Log.containsTokenPrefix("1//"))
        #expect(Log.containsTokenPrefix("🙂Bearer "))
    }
}
