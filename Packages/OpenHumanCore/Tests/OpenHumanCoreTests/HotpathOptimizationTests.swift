import Foundation
import Testing
@testable import OpenHumanCore

@Suite struct HotpathOptimizationTests {
    @Test func base64URLEncodeMatchesFoundationAcrossLengthsAndAllBytes() {
        func referenceEncode(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        #expect(Base64URL.encode(Data()) == "")
        for length in 0...130 {
            let data = Data((0..<length).map { UInt8(($0 * 37 + 13) & 0xFF) })
            let encoded = Base64URL.encode(data)
            #expect(encoded == referenceEncode(data), "mismatch at length \(length)")
            #expect(Base64URL.decode(encoded) == data, "round-trip mismatch at length \(length)")
            #expect(Base64URL.decodedCount(encoded) == length)
        }
        let allBytes = Data(0...255)
        let encodedAll = Base64URL.encode(allBytes)
        #expect(encodedAll == referenceEncode(allBytes))
        #expect(Base64URL.decode(encodedAll) == allBytes)
    }

    @Test func logRedactionMatchesBetweenASCIIFastPathAndUnicodeFallback() {
        let cases: [(String, String)] = [
            ("plain log message with no secrets", "plain log message with no secrets"),
            ("only @ sign and %40 alone", "only @ sign and %40 alone"),
            ("user alice.smith+tag@sub.example.com logged in", "user <email> logged in"),
            ("url /users/bob%40example.org/messages?x=1", "url /users/<email>/messages?x=1"),
            ("Bearer secret_token for a@b.co and ya29.xyz_123", "Bearer <redacted> for <email> and <redacted>"),
            ("refresh 1//abc_DEF-123 done", "refresh <redacted> done"),
            ("trailing dot a@b.com. and dash c@d.org-", "trailing dot <email>. and dash <email>-"),
            ("café alice@example.com done", "café <email> done"),
            ("combining e\u{0301}@example.com stays", "combining e\u{0301}@example.com stays"),
            ("combining a@b\u{0301}.com stays", "combining a@b\u{0301}.com stays"),
            ("prefix near end ya29", "prefix near end ya29"),
            ("prefix near end 1/", "prefix near end 1/"),
            ("prefix near end Beare", "prefix near end Beare"),
        ]
        for (input, expected) in cases {
            #expect(Log.redact(input) == expected, "input: \(String(reflecting: input))")
        }
    }

    @Test func blockMatcherSinglePassPreservesPrecedenceAndBoundaries() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let broad = try #require(BlockRule(kind: .domain, value: "example.com", disposition: .archive, createdAt: now))
        let narrow = try #require(BlockRule(kind: .domain, value: "mail.example.com", disposition: .trash, createdAt: now))
        let narrowTie = try #require(BlockRule(kind: .domain, value: "mail.example.com", disposition: .archive, createdAt: now))
        let sender = try #require(BlockRule(kind: .sender, value: "vip@mail.example.com", disposition: .archive, createdAt: now))

        let rules = [broad, narrow, narrowTie, sender]
        #expect(BlockMatcher.firstMatch(in: rules, address: "VIP+promo@mail.example.com") == sender)
        #expect(BlockMatcher.firstMatch(in: rules, address: "other@mail.example.com") == narrow)
        #expect(BlockMatcher.firstMatch(in: rules, address: "other@sub.mail.example.com") == narrow)
        #expect(BlockMatcher.firstMatch(in: rules, address: "other@example.com") == broad)
        #expect(BlockMatcher.firstMatch(in: rules, address: "other@notexample.com") == nil)
        #expect(BlockMatcher.firstMatch(in: rules, address: "bad@@example.com") == nil)
        #expect(BlockMatcher.firstMatch(in: rules, address: "bad@a..example.com") == nil)

        #expect(BlockMatcher.decide(from: "other@mail.example.com", labelIDs: ["INBOX", "UNREAD"],
                                    rules: rules, defaultDisposition: .archive) == .trash)
        #expect(BlockMatcher.decide(from: "other@mail.example.com", labelIDs: ["INBOX", "SENT"],
                                    rules: rules, defaultDisposition: .archive) == .keep)
        #expect(BlockMatcher.decide(from: "other@mail.example.com", labelIDs: ["UNREAD"],
                                    rules: rules, defaultDisposition: .archive) == .keep)
    }

    @Test func whenParserISOCachedFormattersHandleFractionalAndOffsets() throws {
        let parser = WhenParser(timeZone: TimeZone(identifier: "UTC")!)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let whole = try parser.parse("2026-10-15T09:30:00Z", now: now)
        let frac = try parser.parse("2026-10-15T09:30:00.250Z", now: now)
        let offset = try parser.parse("2026-10-15T11:30:00+02:00", now: now)
        #expect(whole == offset)
        #expect(abs(frac.timeIntervalSince(whole) - 0.25) < 0.0001)
    }
}
