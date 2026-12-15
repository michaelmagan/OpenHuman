import Foundation
import OpenHumanCore
import OpenHumanGmailTesting
import Testing
@testable import OpenHumanGmail

@Suite struct GmailHotpathRegressionTests {
    @Test func retryAfterAndDelayClampExtremeValuesWithoutTrapping() {
        let now = Date(timeIntervalSince1970: 1_792_560_000)
        #expect(RetryAfter.parse("Fri, 31 Dec 9999 23:59:59 GMT", now: now) != nil)
        let huge = RetryPolicy.background.delay(beforeRetry: 100, retryAfter: .seconds(Int64.max / 2), jitter: 1.0)
        #expect(huge > .zero)
        #expect(RetryAfter.parse("Wed, 21 Oct 2026 07:28:00 GMT", now: now) == .seconds(7_680))
    }

    @Test func batchExecutorDoesNotLeakNonRetriedTooLongRetryAfterIntoRetryableItemBackoff() async throws {
        let http = FakeHTTPTransport()
        let clock = InstantClock()
        let limiter = QuotaLimiter(unitsPerMinute: 1_000_000, maxConcurrent: 8, clock: clock)
        let stub = BatchStub { id, attempt in
            switch (id, attempt) {
            case ("m0", 1):
                return BatchExecutorTests.rateLimited(after: "900")
            case ("m1", 1):
                return .init(status: 503, json: "{\"error\":{\"code\":503}}")
            default:
                return BatchExecutorTests.ok(id)
            }
        }
        stub.install(on: http)
        let client = GmailClient(accountEmail: "me@example.com", tokens: StaticTokenProvider(), transport: http,
                                 config: GmailClientConfig(batchSize: 25, userAgent: "t"), clock: clock,
                                 metrics: nil, limiter: limiter, jitter: { 0 })
        let results = try await client.getMessages(ids: ["m0", "m1"], format: .minimal, metadataHeaders: [],
                                                   priority: .interactive)
        #expect(stub.batches == [["m0", "m1"], ["m1"]])
        guard case .failure(.rateLimited(let after)) = results[0].result else {
            Issue.record("expected m0 to fail with rateLimited")
            return
        }
        #expect(after == .seconds(900))
        guard case .success(let msg) = results[1].result else {
            Issue.record("expected m1 to succeed on retry")
            return
        }
        #expect(msg.id == "m1")
        #expect(clock.sleeps.allSatisfy { $0 < 10 }, "m1 backoff must not sleep for m0's non-retried 900s: \(clock.sleeps)")
    }

    @Test func paginationStopsOnEmptyNextPageToken() async throws {
        let http = FakeHTTPTransport()
        http.on("GET", "/gmail/v1/users/me/threads") { _ in
            FakeHTTPTransport.json(200, ["threads": [["id": "t1"]], "nextPageToken": ""])
        }
        let clock = InstantClock()
        let client = GmailClient(accountEmail: "me@example.com", tokens: StaticTokenProvider(), transport: http,
                                 config: GmailClientConfig(userAgent: "t"), clock: clock, metrics: nil,
                                 limiter: QuotaLimiter(unitsPerMinute: 1_000_000, maxConcurrent: 4, clock: clock),
                                 jitter: { 0 })
        let threads = try await client.allThreadStubs(ListQuery(), priority: .sync, maxPages: 5)
        #expect(threads.map(\.id) == ["t1"])
        #expect(http.requests.count == 1)
    }

    @Test func outgoingUploadAndRecipientExtractionHandleLargeBodiesWithHeaderLikeBreaks() throws {
        let bigBody = String(repeating: "line1\r\n\r\nline2\n\nline3\r\n", count: 2_000)
        let rfc822 = Data("From: a@example.com\r\nTo: Bob <bob@example.org>,\r\n Carol <carol@example.org>\r\nCc: dave@example.net\r\n\r\n\(bigBody)".utf8)
        let boundary = "oh_upload_test123"
        let multipart = Data(("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n{\"threadId\":\"t1\"}"
            + "\r\n--\(boundary)\r\nContent-Type: message/rfc822\r\n\r\n").utf8)
            + rfc822 + Data("\r\n--\(boundary)--\r\n".utf8)
        let req = HTTPRequest(method: "POST", url: URL(string: "https://gmail.googleapis.com/upload/gmail/v1/users/me/messages/send")!,
                              headers: ["Content-Type": "multipart/related; boundary=\(boundary)"], body: multipart)
        let upload = try Upload.parse(req).get()
        #expect(upload.message == rfc822)
        let recipients = try #require(OutgoingRecipients.addresses(inRFC822: upload.message))
        #expect(recipients == ["bob@example.org", "carol@example.org", "dave@example.net"])

        let lfMessage = Data("To: one@example.com\n\nbody\r\n\r\nmore".utf8)
        #expect(OutgoingRecipients.addresses(inRFC822: lfMessage) == ["one@example.com"])

        let adjacentDelimiters = Data("--\(boundary)\r\n\r\n--\(boundary)\r\n--\(boundary)--".utf8)
        let badReq = HTTPRequest(method: "POST", url: req.url, headers: req.headers, body: adjacentDelimiters)
        if case .success = Upload.parse(badReq) {
            Issue.record("adjacent delimiters without part body must be rejected")
        }
    }

    @Test func rfc3339FastPathMatchesISO8601FormatterAcrossShapesAndInvalidDates() {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let valid = [
            "1970-01-01T00:00:00Z",
            "1969-12-31T23:59:59Z",
            "2024-02-29T12:34:56Z",
            "2026-10-15T09:30:00+02:00",
            "2026-10-15T09:30:00-07:00",
            "2026-10-15T09:30:00.123Z",
            "2026-10-15T09:30:00.123456+05:30",
            "2026-10-15t09:30:00z",
        ]
        for text in valid {
            let expected = iso.date(from: text) ?? isoFrac.date(from: text)
            let got = RFC3339.date(text)
            #expect(got != nil && expected != nil, "\(text)")
            if let got, let expected {
                #expect(abs(got.timeIntervalSince(expected)) < 0.000001, "\(text): got \(got) vs \(expected)")
            }
        }
        #expect(RFC3339.date("2023-02-29T00:00:00Z") == nil)
        #expect(RFC3339.date("2026-13-01T00:00:00Z") == nil)
        #expect(RFC3339.date("not-a-date") == nil)
        #expect(RFC3339.day("2026-10-16", in: .gmt) == Date(timeIntervalSince1970: 1_792_108_800))
    }

    @Test func jsonCodecsPoolHandlesConcurrentEncodeAndDecode() async throws {
        struct Sample: Codable, Equatable, Sendable {
            var b: Int
            var a: String
        }
        try await withThrowingTaskGroup(of: Sample.self) { group in
            for i in 0..<32 {
                group.addTask {
                    let original = Sample(b: i, a: "item-\(i)")
                    let data = try JSONCodecs.encodeSorted(original)
                    #expect(String(decoding: data, as: UTF8.self) == "{\"a\":\"item-\(i)\",\"b\":\(i)}")
                    return try JSONCodecs.decode(Sample.self, from: data)
                }
            }
            var seen = Set<Int>()
            for try await item in group { seen.insert(item.b) }
            #expect(seen.count == 32)
        }
    }
}
