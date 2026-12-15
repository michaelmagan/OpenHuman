import Foundation
import MailModel
import OpenHumanAI
import Synchronization
import Testing
@testable import MailFeatures

final class CancellingVerdict: Sendable {
    private let error: Mutex<(any Error & Sendable)?>

    init(throwing error: any Error & Sendable) {
        self.error = Mutex(error)
    }

    func succeedFromNowOn() { error.withLock { $0 = nil } }

    func verdict(_ input: ClassificationInput) throws -> AutoLabelCategory? {
        if let error = error.withLock({ $0 }) { throw error }
        return .marketing
    }
}

@MainActor
@Suite struct AutoLabelCancellationTests {
    typealias F = AutoLabelFixture

    @Test(arguments: [CancellationKind.task, .provider])
    func aCancelledClassificationIsNotAFailureAndIsAskedAgain(_ kind: CancellationKind) async throws {
        let script = CancellingVerdict(throwing: kind.error)
        let f = F(writes: false, verdict: { try script.verdict($0) })
        #expect(await f.center.classifyRecent() > 0)
        let askedWhileCancelled = Set(f.log.all)
        #expect(!askedWhileCancelled.isEmpty)
        #expect(f.center.failures == 0, "a cancelled request is not a failed one")
        #expect(try await f.index.entries(account: F.work).allSatisfy { $0.source != .model })

        let rows = try await f.inbox()
        let cancelled = rows.filter { askedWhileCancelled.contains(Self.key($0.id)) }
        #expect(!cancelled.isEmpty)
        #expect(cancelled.allSatisfy { f.center.seen[$0.id] == nil },
                "a cancelled row must be queued again by the next inbox update")

        script.succeedFromNowOn()
        let callsBefore = f.center.modelCalls
        await f.center.classifyRecent()
        #expect(f.center.modelCalls > callsBefore, "the cancelled threads are asked again in the same session")
        #expect(f.center.failures == 0)
        let classified = Set(try await f.index.entries(account: F.work).filter { $0.source == .model }.map(\.thread))
        #expect(cancelled.allSatisfy { classified.contains($0.id.gmailThreadID) })
    }

    @Test func aRealFailureIsStillCountedAndNotRetried() async throws {
        let script = CancellingVerdict(throwing: AIError.invalidOutput("not JSON"))
        let f = F(writes: false, verdict: { try script.verdict($0) })
        await f.center.classifyRecent()
        let failures = f.center.failures
        #expect(failures > 0)
        script.succeedFromNowOn()
        let callsBefore = f.center.modelCalls
        await f.center.classifyRecent()
        #expect(f.center.modelCalls == callsBefore, "a failed attempt is not repeated for the same message")
        #expect(f.center.failures == failures)
    }

    @Test func cancellationIsRecognised() {
        #expect(AutoLabelCenter.isCancellation(CancellationError()))
        #expect(AutoLabelCenter.isCancellation(AIError.cancelled))
        #expect(!AutoLabelCenter.isCancellation(AIError.timeout))
        #expect(!AutoLabelCenter.isCancellation(AIError.invalidOutput("x")))
    }

    private static func key(_ id: ThreadKey) -> String { "\(id.account.rawValue).\(id.gmailThreadID.rawValue)" }
}

enum CancellationKind: Sendable, CustomTestStringConvertible {
    case task, provider

    var error: any Error & Sendable {
        switch self {
        case .task: return CancellationError()
        case .provider: return AIError.cancelled
        }
    }

    var testDescription: String {
        switch self {
        case .task: return "CancellationError"
        case .provider: return "AIError.cancelled"
        }
    }
}
