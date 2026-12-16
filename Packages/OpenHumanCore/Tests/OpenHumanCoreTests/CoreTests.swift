import Foundation
import Testing
@testable import OpenHumanCore

@Suite struct IdentifierTests {
    @Test func rawValueCodingIsSingleValue() throws {
        let data = try JSONEncoder().encode([GmailThreadID("abc")])
        #expect(String(decoding: data, as: UTF8.self) == "[\"abc\"]")
        let ids = try JSONDecoder().decode([AccountID].self, from: Data("[3,1]".utf8))
        #expect(ids.sorted() == [AccountID(1), AccountID(3)])
        #expect(HistoryID(5) < HistoryID(9))
    }

    @Test func sharedNamesUseConstantPrefix() {
        #expect(OHIdentifiers.prefix == "dev.openhuman.mail")
        #expect(OHIdentifiers.keychainService == "dev.openhuman.mail.oauth.v1")
        #expect(OHIdentifiers.storeChangedNotification == "dev.openhuman.mail.store.changed")
        #expect(OHIdentifiers.logSubsystem == "dev.openhuman.mail")
    }
}

@Suite struct Base64URLTests {
    @Test func roundTripAndTolerance() {
        let bytes = Data([0xfb, 0xff, 0xbf, 0x00, 0x10])
        let s = Base64URL.encode(bytes)
        #expect(!s.contains("+") && !s.contains("/") && !s.contains("="))
        #expect(Base64URL.decode(s) == bytes)
        #expect(Base64URL.decode(s + "=") == bytes)
        #expect(Base64URL.decode("aGVs\nbG8") == Data("hello".utf8))
        #expect(Base64URL.decode("a") == nil)
    }

    @Test func matchesPreviousDecoderForSeededASCIIInputs() {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+-/_".utf8)
        let whitespace: [UInt8] = [0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x20]
        let invalid: [UInt8] = [0x00, 0x21, 0x3f, 0x7f]
        let padding = UInt8(ascii: "=")
        var state: UInt64 = 0x42b8_f3d7_6ab5_31d9
        func next(_ upperBound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int((state >> 32) % UInt64(upperBound))
        }

        for sample in 0..<5_000 {
            var bytes = (0..<next(289)).map { _ in alphabet[next(alphabet.count)] }
            if sample.isMultiple(of: 2) {
                for _ in 0..<next(8) {
                    bytes.insert(whitespace[next(whitespace.count)], at: next(bytes.count + 1))
                }
            }
            if sample.isMultiple(of: 3) {
                bytes.insert(padding, at: next(bytes.count + 1))
            }
            if sample.isMultiple(of: 5) {
                bytes.append(contentsOf: repeatElement(padding, count: next(3) + 1))
            }
            if sample.isMultiple(of: 7) {
                bytes.insert(invalid[next(invalid.count)], at: next(bytes.count + 1))
            }
            expectEquivalent(String(decoding: bytes, as: UTF8.self))
        }
    }

    @Test func matchesPreviousDecoderAtASCIIAndPaddingBoundaries() {
        for byte in UInt8(0)...127 {
            expectEquivalent(String(decoding: [65, byte, 65, 65], as: UTF8.self))
            expectEquivalent(String(decoding: [65, 65, 61, byte], as: UTF8.self))
        }
        for input in ["", "=", "A", "AB", "AAB", "_-", "__/", "AAAAA", "AA = invalid", "\t\r\n"] {
            expectEquivalent(input)
        }
    }

    @Test func rejectsNonASCIIWhitespaceBeforePadding() {
        #expect(Base64URL.decode("Y\u{00a0}Q") == nil)
        #expect(Base64URL.decodedCount("Y\u{00a0}Q") == nil)
        #expect(Base64URL.decode("YQ=\u{00a0}") == Data("a".utf8))
        #expect(Base64URL.decodedCount("YQ=\u{00a0}") == 1)
    }

    @Test func roundTripsThreeMiB() {
        let bytes = Data((0..<(3 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8)) })
        let encoded = Base64URL.encode(bytes)
        #expect(Base64URL.decode(encoded) == bytes)
        #expect(Base64URL.decodedCount(encoded) == bytes.count)
    }

    private func expectEquivalent(_ input: String) {
        let reference = previousDecode(input)
        let actual = Base64URL.decode(input)
        #expect(actual == reference, "input \(String(reflecting: input))")
        #expect(Base64URL.decodedCount(input) == reference?.count, "input \(String(reflecting: input))")
    }

    private func previousDecode(_ string: String) -> Data? {
        var s = String(string.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        s = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s = String(s.prefix { $0 != "=" })
        switch s.count % 4 {
        case 1: return nil
        case 2: s += "=="
        case 3: s += "="
        default: break
        }
        return Data(base64Encoded: s)
    }
}

@Suite struct RedactionTests {
    @Test(arguments: [
        ("token ya29.a0AfH6SMBx-y_z end", "token <redacted> end"),
        ("refresh=1//0gAbC-dEf_123 ok", "refresh=<redacted> ok"),
        ("Authorization: Bearer abc.def", "Authorization: Bearer <redacted>"),
        ("account_id=3 threads=50", "account_id=3 threads=50"),
        ("ya29. alone", "ya29. alone"),
        ("sendAs Dana.Ruiz+x@mail.example.com refused", "sendAs <email> refused"),
        ("path users/dana%40example.org/messages", "path users/<email>/messages"),
        ("from a@b.example.", "from <email>."),
        ("two a@x.example,b@y.example", "two <email>,<email>"),
        ("kept: @example.com a@b x@localhost 1@2", "kept: @example.com a@b x@localhost 1@2"),
    ])
    func redacts(input: String, expected: String) {
        #expect(Log.redact(input) == expected)
    }

    @Test func aTokenAndAnAddressInOneLine() {
        #expect(Log.redact("Bearer abc.def for me@example.com") == "Bearer <redacted> for <email>")
    }
}

@Suite struct TestClockTests {
    @Test func sleepersResumeInDeadlineOrder() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 0))
        let order = Order()
        async let a: Void = { try await clock.sleep(for: .seconds(30)); await order.add("a") }()
        async let b: Void = { try await clock.sleep(for: .seconds(10)); await order.add("b") }()
        while clock.sleeperCount < 2 { await Task.yield() }
        #expect(clock.nextDeadline == Date(timeIntervalSince1970: 10))
        clock.advance(by: .seconds(10))
        try await b
        #expect(await order.items == ["b"])
        #expect(clock.sleeperCount == 1)
        clock.advance(by: .seconds(20))
        try await a
        #expect(await order.items == ["b", "a"])
        #expect(clock.now == Date(timeIntervalSince1970: 30))
    }

    @Test func pastDeadlineReturnsImmediately() async throws {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        try await clock.sleep(until: Date(timeIntervalSince1970: 50))
        #expect(clock.sleeperCount == 0)
    }

    @Test func cancellationThrows() async {
        let clock = TestClock()
        let task = Task { try await clock.sleep(for: .seconds(60)) }
        while clock.sleeperCount < 1 { await Task.yield() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(clock.sleeperCount == 0)
    }

    @Test func neverMovesBackwards() {
        let clock = TestClock(now: Date(timeIntervalSince1970: 100))
        clock.advance(to: Date(timeIntervalSince1970: 50))
        #expect(clock.now == Date(timeIntervalSince1970: 100))
    }

    actor Order {
        var items: [String] = []
        func add(_ s: String) { items.append(s) }
    }
}
