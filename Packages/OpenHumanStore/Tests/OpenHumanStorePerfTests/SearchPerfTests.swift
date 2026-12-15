import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite(.serialized) struct SearchPerfTests {
    @Test(.enabled(if: PerfEnvironment.enabled)) func searchPagesAndObservation() async throws {
        let directory = FileManager.default.temporaryDirectory // temp-ok: removed by the defer below
            .appendingPathComponent("oh-perf-search-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MailStore.open(StoreOptions(location: StoreLocation(directory: directory), processKind: .test,
                                                    appVersion: "perf"))
        defer { try? store.close() }

        let config: SyntheticCorpus.Config
        switch PerfEnvironment.corpusName {
        case "small": config = .small
        case "spec": config = .spec
        default: config = .perf
        }
        let corpus = try SyntheticCorpus.generate(config, in: store)
        try store.write { try $0.execute(sql: "ANALYZE") }

        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let ranking = BM25RecencyRanking()
        let probes = [
            ("search 2 terms, 50 hits", "invoice project"),
            ("search 1 common term, 50 hits", "invoice"),
            ("search structured from:, 50 hits", "from:user0@example.com"),
        ]
        var report = PerfReport()
        for (name, text) in probes {
            let query = try store.parseSearch(text)
            func search() throws -> SearchPage {
                try store.search(query, accounts: nil, after: nil, limit: 50, ranking: ranking, now: now)
            }
            let page = try search()
            if PerfEnvironment.corpusName == "small" {
                try #require(!page.hits.isEmpty, "\(text)")
            } else {
                try #require(page.hits.count == 50, "\(text)")
            }
            report.add(try measure(name, budgetMs: nil, samples: 30) { _ in _ = try search() })
        }

        let account = try #require(corpus.accounts.first)
        report.add(try await measureArchiveRefetch(in: store, account: account))
        print(report.render(header: [
            "build: \(PerfEnvironment.buildKind)",
            "corpus: \(PerfEnvironment.corpusName), \(corpus.threadCount) threads, \(corpus.messageCount) messages, seed \(config.seed)",
        ]))
    }

    private func measureArchiveRefetch(in store: MailStore, account: AccountID) async throws -> Sample {
        let query = try store.parseSearch("in:inbox")
        let collector = PerfCollector(store.observeSearch(query, accounts: [account], limit: 50))
        defer { collector.stop() }
        let receivedInitialPage = await collector.wait { !$0.isEmpty }
        try #require(receivedInitialPage)

        var latencies: [Double] = []
        for _ in 0..<5 {
            let pages = collector.values
            let victim = try #require(pages.last?.hits.first?.thread.ref)
            let receipt = try store.apply(.archive([victim]), origin: .app)
            let committed = ContinuousClock.now
            try #require(!receipt.operationIDs.isEmpty)

            let refetched = await collector.wait { updated in
                updated.dropFirst(pages.count).contains { page in
                    !page.hits.contains { $0.thread.id == victim.rowID }
                }
            }
            let observed = ContinuousClock.now
            try #require(refetched)
            latencies.append(milliseconds(observed - committed))
        }
        return Sample(name: "observeSearch refetch after one archive", budgetMs: nil, millis: latencies)
    }
}
