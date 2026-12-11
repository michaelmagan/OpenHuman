import Foundation
import GRDB
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite(.serialized) struct ListReadPerfTests {
    @Test(.enabled(if: PerfEnvironment.enabled)) func listReads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("oh-list-perf-\(UUID().uuidString)") // temp-ok: opt-in benchmark removes it in defer
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MailStore.open(StoreOptions(location: StoreLocation(directory: dir), processKind: .test,
                                                   observeExternalChanges: false, appVersion: "perf"))
        defer { try? store.close() }
        let config: SyntheticCorpus.Config = switch PerfEnvironment.corpusName {
        case "small": .small
        case "spec": .spec
        default: .perf
        }
        let corpus = try SyntheticCorpus.generate(config, in: store)
        try store.write { try $0.execute(sql: "ANALYZE") }
        let account = try #require(corpus.accounts.first)
        let allMail = MailboxView.system(account, .allMail)
        func window() throws -> ThreadWindow {
            try store.read { try MailStore.window(view: allMail, limit: 2000, in: $0) }
        }

        var report = PerfReport()
        let initialWindow = try window()
        #expect(initialWindow.items.count == min(2000, initialWindow.totalCount))

        let clock = ContinuousClock()
        var coldWindow = Sample(name: "window 2000 cold", budgetMs: nil, millis: [])
        for _ in 0..<30 {
            ParticipantsMemo.shared.removeAll()
            coldWindow.millis.append(milliseconds(try clock.measure { _ = try window() })) // flake-ok: opt-in benchmark, no assertion on timing
        }
        report.add(coldWindow)
        report.add(try measure("window 2000 warm", budgetMs: 15, samples: 30) { _ in
            _ = try window()
        })

        let userLabel = try #require(corpus.userLabelIDs.first)
        let views: [MailboxView] = [.system(account, .inbox), allMail, .system(account, .sent),
                                    .label(account, userLabel), .splitOther(account), .system(account, .starred)]
        report.add(try measure("threadPage 50, six views", budgetMs: 2, samples: 300) { i in
            _ = try store.threadPage(view: views[abs(i) % views.count], after: nil, limit: 50)
        })

        let big = try #require(corpus.thirtyMessageThread)
        let ref = try #require(try store.thread(account: big.account, gmailThreadID: big.gmailThreadID))
        #expect(try store.threadDetail(ref.rowID)?.messages.count == 30)
        report.add(try measure("threadDetail 30 messages", budgetMs: 3, samples: 150) { _ in
            _ = try store.threadDetail(ref.rowID)
        })

        let targets = initialWindow.items.filter { $0.unreadCount == 0 }.prefix(50)
        if PerfEnvironment.corpusName != "small" { try #require(targets.count == 50) }
        for target in targets {
            let receipt = try store.apply(.markUnread([target.ref]), origin: .app)
            try #require(receipt.operationIDs.count == 1)
        }
        #expect(try window().items.filter(\.hasPendingChanges).count == targets.count)
        report.add(try measure("window 2000 with \(targets.count) live ops", budgetMs: 15, samples: 30) { _ in
            _ = try window()
        })

        let text = report.render(header: [
            "build: \(PerfEnvironment.buildKind)",
            "corpus: \(PerfEnvironment.corpusName), \(corpus.threadCount) threads, \(corpus.messageCount) messages, seed \(config.seed)",
            "host: \(ProcessInfo.processInfo.processorCount) cores, \(ProcessInfo.processInfo.operatingSystemVersionString)",
        ])
        print(text)
        if let path = PerfEnvironment.reportPath {
            try text.write(toFile: path + ".list-reads", atomically: true, encoding: .utf8)
        }
        if PerfEnvironment.enforce {
            for sample in report.samples where !sample.withinBudget {
                Issue.record("over budget: \(sample.name) p95 \(sample.p95) ms > \(sample.budgetMs ?? 0) ms")
            }
        }
    }
}
