import Foundation
import Synchronization
import Testing

@testable import OpenHumanAI
@testable import OpenHumanAITesting

final class SchedulingHintProbe: AIProvider, Sendable {
    struct Seen: Sendable, Hashable {
        var task: AITask
        var atRun: AISchedulingHint
        var inProducer: AISchedulingHint
    }

    let id: AIProviderID
    let displayName = "Hint probe"
    private let respond: @Sendable (AIRequest, Int) -> FakeResponse
    private let opened = Mutex(0)
    private let recorded = Mutex<[Seen]>([])

    init(id: AIProviderID = .appleSystem,
         respond: @escaping @Sendable (AIRequest, Int) -> FakeResponse = { request, _ in
             FakeAIProvider.cannedScript(request)
         }) {
        self.id = id
        self.respond = respond
    }

    var opens: Int { opened.withLock { $0 } }
    var seen: [Seen] { recorded.withLock { $0 } }

    func capabilities() async -> AICapabilities { .fake(contextTokens: 8_192) }
    func availability() async -> AIAvailability { .available }
    func countTokens(_ text: String) async -> Int { TokenHeuristic.count(text) }

    func run(_ request: AIRequest) -> AsyncThrowingStream<AIEvent, Error> {
        let atRun = AISchedulingHint.current
        let index = opened.withLock { count in
            defer { count += 1 }
            return count
        }
        let response = respond(request, index)
        let id = self.id
        return AsyncThrowingStream { continuation in
            let task = Task {
                let inProducer = AISchedulingHint.current
                self.recorded.withLock { $0.append(Seen(task: request.task, atRun: atRun, inProducer: inProducer)) }
                do {
                    for try await event in FakeAIProvider.stream(response, providerID: id) { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Cancels the task that records a failed request, between the failure and anything the caller does next.
struct CancelOnFailureSink: AIActivitySink {
    func record(_ record: AIActivityRecord) async {
        guard case .failed = record.outcome else { return }
        withUnsafeCurrentTask { $0?.cancel() }
    }
}

@Suite struct LocalWorkloadTests {
    func hints(_ probe: SchedulingHintProbe) -> Set<AISchedulingHint> {
        Set(probe.seen.flatMap { [$0.atRun, $0.inProducer] })
    }

    @Test func theHintFollowsTheTriggerAndLeavesTheWorkloadAlone() {
        #expect(AISchedulingHint.current == .interactive)
        #expect(AISchedulingHint.hint(for: .summarize, trigger: .user) == .interactive)
        #expect(AISchedulingHint.hint(for: .searchPlan, trigger: .user) == .interactive)
        #expect(AISchedulingHint.hint(for: .replyOptions, trigger: .user) == .interactive)
        #expect(AISchedulingHint.hint(for: .classify, trigger: .user) == .background)
        #expect(AISchedulingHint.hint(for: .summarize, trigger: .automatic) == .background)
        #expect(AISchedulingHint.hint(for: .replyOptions, trigger: .automatic) == .background)
        #expect(ProviderSelectionPolicy.workload(for: .searchPlan, trigger: .user) == .background)
        #expect(ProviderSelectionPolicy.workload(for: .replyOptions, trigger: .automatic) == .autoQuickReplies)
    }

    @Test func aUserSummaryIsInteractive() async throws {
        let probe = SchedulingHintProbe()
        let features = makeFeatures([probe])
        let events = try await AISchedulingHint.$current.withValue(.background) {
            try await collect(features.summarize(SyntheticThreads.short()))
        }
        #expect(summaryProvenance(events)?.providerID == .appleSystem)
        #expect(!probe.seen.isEmpty)
        #expect(hints(probe) == [.interactive])
        #expect(AISchedulingHint.current == .interactive)
    }

    @Test func anAutomaticSummaryIsBackground() async throws {
        let probe = SchedulingHintProbe()
        let features = makeFeatures([probe])
        let events = try await collect(features.summarize(SyntheticThreads.short(trigger: .automatic)))
        #expect(summaryProvenance(events)?.providerID == .appleSystem)
        #expect(!probe.seen.isEmpty)
        #expect(hints(probe) == [.background])
    }

    @Test func aUserSearchIsInteractiveAndStillOnDevice() async throws {
        let probe = SchedulingHintProbe()
        let result = try await makeFeatures([probe]).planSearch("invoices from Sarah last month", accountKey: nil)
        #expect(result.provenance.providerID == .appleSystem)
        #expect(probe.seen.map(\.task) == [.searchPlan])
        #expect(hints(probe) == [.interactive])
    }

    @Test func automaticQuickRepliesAreBackgroundAndRequestedRepliesAreInteractive() async throws {
        let automatic = SchedulingHintProbe()
        let auto = makeFeatures([automatic], settings: AISettings(draftReplies: .onDeviceAuto))
        #expect(try await auto.replyOptions(SyntheticThreads.short(trigger: .automatic), userName: "Sam").count == 3)
        #expect(automatic.seen.map(\.task) == [.replyOptions])
        #expect(hints(automatic) == [.background])

        let requested = SchedulingHintProbe()
        let onDemand = makeFeatures([requested])
        #expect(try await onDemand.replyOptions(SyntheticThreads.short(), userName: "Sam").count == 3)
        #expect(requested.seen.map(\.task) == [.replyOptions])
        #expect(hints(requested) == [.interactive])
    }

    @Test func modelClassificationIsBackground() async throws {
        let probe = SchedulingHintProbe()
        let result = try await makeFeatures([probe]).classify(SyntheticThreads.short())
        #expect(result.providerID == .appleSystem)
        #expect(probe.seen.map(\.task) == [.classify])
        #expect(hints(probe) == [.background])
    }

    @Test func aCancelledRequestOpensNoStream() async throws {
        let probe = SchedulingHintProbe()
        let features = makeFeatures([probe])
        let error = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await aiError { _ = try await features.replyOptions(SyntheticThreads.short(), userName: "Sam") }
        }.value
        #expect(error == .cancelled)
        #expect(probe.opens == 0)
    }

    @Test func cancellationBeforeTheOverflowRetryOpensNoSecondStream() async throws {
        let probe = SchedulingHintProbe { _, index in
            index == 0 ? .fail(.contextOverflow(counted: 9_000, limit: 8_192)) : .text(replyJSON)
        }
        let features = makeFeatures([probe], activity: CancelOnFailureSink())
        let error = await Task {
            await aiError { _ = try await features.replyOptions(SyntheticThreads.short(), userName: "Sam") }
        }.value
        #expect(error == .cancelled)
        #expect(probe.opens == 1)

        let control = SchedulingHintProbe { _, index in
            index == 0 ? .fail(.contextOverflow(counted: 9_000, limit: 8_192)) : .text(replyJSON)
        }
        #expect(try await makeFeatures([control]).replyOptions(SyntheticThreads.short(), userName: "Sam").count == 3)
        #expect(control.opens == 2)
    }
}
