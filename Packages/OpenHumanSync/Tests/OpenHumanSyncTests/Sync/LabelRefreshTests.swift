import OpenHumanGmail
import OpenHumanGmailTesting
import Testing
@testable import OpenHumanSync

@Suite struct LabelRefreshTests {
    @Test func concurrentStaleRefreshesShareOneRequest() async throws {
        let h = try SyncHarness(recording: true)
        let recorder = try #require(h.recorder)
        let syncer = h.syncer
        let gate = AsyncGate()
        recorder.setHook { call, count in
            if call.method == .listLabels && count == 1 { await gate.wait() }
        }
        let started = Counter()
        let maxAge = Duration.seconds(600)

        @Sendable func refresh(_ syncer: isolated AccountSyncer) async throws {
            started.increment()
            try await syncer.refreshLabelsIfStale(maxAge: maxAge)
        }

        async let first: Void = refresh(syncer)
        async let second: Void = refresh(syncer)
        do {
            defer { gate.open() }
            try await eventually("both refreshes started with the first request held") {
                started.current == 2 && gate.waiting == 1
            }
        }

        _ = try await (first, second)
        #expect(await h.gmail.callCount(.listLabels) == 1)

        try await syncer.refreshLabelsIfStale(maxAge: maxAge)
        #expect(await h.gmail.callCount(.listLabels) == 1)
    }
}
