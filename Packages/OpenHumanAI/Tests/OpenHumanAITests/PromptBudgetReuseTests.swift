import Foundation
import Synchronization
import Testing

@testable import OpenHumanAI
@testable import OpenHumanAITesting

@Suite struct PromptBudgetReuseTests {
    @Test func askInboxCountsSystemTrustedAndFittingCandidatesOnce() async throws {
        let provider = CountingBudgetProvider(
            capabilities: .fake(contextTokens: 16_384),
            responses: [.text("The budget was approved.\nSources: c1")])
        let sink = RecordingTraceSink()
        let features = provider.makeFeatures(traces: sink)
        let candidates = (1...4).map { index in
            AIMessageInput(
                messageKey: "c\(index)", from: "Sender \(index) <s\(index)@example.com>",
                date: fixedNow.addingTimeInterval(Double(-index) * 3_600),
                bodyText: "Budget note \(index): the offsite review was approved.", subject: "Budget \(index)")
        }

        let events = try await collect(features.askInbox("offsite budget", candidates: candidates))
        let request = try #require(provider.requests.first)
        #expect(provider.requests.count == 1)
        #expect(provider.countedSystem.count == 1)
        #expect(provider.countedTrusted.count == 1)
        let expectedUntrusted = Untrusted.render(request.untrusted, nonce: request.nonce)
        #expect(provider.countedUntrusted == [expectedUntrusted])
        let expected = CountingBudgetProvider.exactCount(request.system)
            + CountingBudgetProvider.exactCount(Untrusted.renderTrusted(request.trusted, nonce: request.nonce))
            + CountingBudgetProvider.exactCount(expectedUntrusted)
        let trace = try #require(await sink.traces.last)
        #expect(trace.countedInputTokens == expected)
        let completed = events.compactMap { if case .completed(let report) = $0 { return report } else { return nil } }.first
        #expect(completed?.countedInputTokens == expected)
    }

    @Test func askInboxCancellationDuringExcerptProbesStopsInference() async throws {
        let pause = BudgetProbePause()
        let provider = CountingBudgetProvider(
            capabilities: .fake(contextTokens: 16_384),
            responses: [.text("Answer.\nSources: c1")],
            beforeCounting: { text in
                if text.hasPrefix("<email_data nonce=") { await pause.suspend() }
            })
        let features = provider.makeFeatures()
        let candidates = [
            AIMessageInput(
                messageKey: "c1", from: "Sender <s@example.com>", date: fixedNow,
                bodyText: String(repeating: "Budget details. ", count: 80), subject: "Budget"),
        ]

        let task = Task {
            defer { pause.finish() }
            return try await collect(features.askInbox("budget", candidates: candidates))
        }
        #expect(await pause.waitUntilPaused())
        task.cancel()
        await pause.resume()
        let error = await aiError { _ = try await task.value }
        #expect(error == .cancelled)
        #expect(provider.countedUntrusted.count == 1)
        #expect(provider.requests.isEmpty)
    }

    @Test func rewriteCountsSystemTrustedAndFittingConversationOnce() async throws {
        let provider = CountingBudgetProvider(
            capabilities: .fake(contextTokens: 16_384),
            responses: [.text("Sounds good, see you Tuesday.")])
        let sink = RecordingTraceSink()
        let features = provider.makeFeatures(traces: sink)
        let thread = SyntheticThreads.short()

        _ = try await collect(features.rewrite("sure tues ok", instruction: "Make it friendlier", context: thread))
        let request = try #require(provider.requests.first)
        #expect(provider.requests.count == 1)
        #expect(provider.countedSystem.count == 1)
        #expect(provider.countedTrusted.count == 1)
        // One count for the standalone draft cap check and one count for the fitting conversation + draft block.
        let expectedUntrusted = Untrusted.render(request.untrusted, nonce: request.nonce)
        #expect(provider.countedUntrusted.count == 2)
        #expect(provider.countedUntrusted.last == expectedUntrusted)
        let expected = CountingBudgetProvider.exactCount(request.system)
            + CountingBudgetProvider.exactCount(Untrusted.renderTrusted(request.trusted, nonce: request.nonce))
            + CountingBudgetProvider.exactCount(expectedUntrusted)
        let trace = try #require(await sink.traces.last)
        #expect(trace.countedInputTokens == expected)
    }

    @Test func replyOptionsCountsFittingThreadOnce() async throws {
        let provider = CountingBudgetProvider(
            capabilities: .fake(contextTokens: 16_384),
            responses: [.text(replyJSON)])
        let sink = RecordingTraceSink()
        let features = provider.makeFeatures(traces: sink)

        let result = try await features.replyOptionsResult(SyntheticThreads.short(), userName: "Sam")
        let request = try #require(provider.requests.first)
        #expect(result.options.count == AIPolicy.replyOptionCount)
        let expectedUntrusted = Untrusted.render(request.untrusted, nonce: request.nonce)
        #expect(provider.countedUntrusted == [expectedUntrusted])
        let expected = CountingBudgetProvider.exactCount(request.system)
            + CountingBudgetProvider.exactCount(Untrusted.renderTrusted(request.trusted, nonce: request.nonce))
            + CountingBudgetProvider.exactCount(expectedUntrusted)
        let trace = try #require(await sink.traces.last)
        #expect(trace.countedInputTokens == expected)
    }

    @Test func followUpCountsFittingInputOnce() async throws {
        let json = #"{"needsFollowUp":true,"reason":"Asked for confirmation","suggestedDays":2}"#
        let provider = CountingBudgetProvider(
            id: .appleSystem, capabilities: .fake(contextTokens: 16_384), responses: [.text(json)])
        let features = provider.makeFeatures()
        let earlier = AIMessageInput(
            messageKey: "m0", from: "Dana <dana@example.com>", date: fixedNow.addingTimeInterval(-3_600),
            bodyText: "Here is the draft.")
        let input = FollowUpInput(
            messageKey: "m1", threadKey: "t1", subject: "Contract", from: "Sam <sam@example.com>",
            text: "Could you confirm by Friday?", sentAt: fixedNow, context: [earlier], accountKey: "work")

        let result = try await features.detectFollowUp(input)
        let request = try #require(provider.requests.first)
        #expect(result.needsFollowUp)
        #expect(provider.countedUntrusted == [Untrusted.render(request.untrusted, nonce: request.nonce)])
    }

    @Test func draftSchedulingReplyCountsFittingInputOnce() async throws {
        let provider = CountingBudgetProvider(
            id: .appleSystem, capabilities: .fake(contextTokens: 16_384),
            responses: [.text("Tuesday at 10:00 works for me.")])
        let features = provider.makeFeatures()
        let draft = SchedulingDraftInput(
            thread: SyntheticThreads.short(), instruction: "Accept Tuesday at 10:00.", timeLines: ["Tue 10:00"])

        let result = try await features.draftSchedulingReply(draft)
        let request = try #require(provider.requests.first)
        #expect(!result.body.isEmpty)
        #expect(provider.countedUntrusted == [Untrusted.render(request.untrusted, nonce: request.nonce)])
    }

    @Test func chunkerTruncateStopsImmediatelyOnCancellation() async throws {
        let pause = BudgetProbePause()
        let probes = Mutex(0)
        let text = String(repeating: "Sentence one here. ", count: 20)

        let task = Task {
            defer { pause.finish() }
            return try await Chunker.truncate(text) { _ in
                let count = probes.withLock { count -> Int in
                    count += 1
                    return count
                }
                if count == 1 { await pause.suspend() }
                return false
            }
        }
        #expect(await pause.waitUntilPaused())
        task.cancel()
        await pause.resume()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(probes.withLock { $0 } == 1)
    }

    @Test func cachedPromptDigestsMatchDirectHashesForBundledAndOverriddenLibraries() throws {
        let bundled = PromptLibrary.standard
        let preamble = try bundled.template(named: PromptLibrary.preambleName)
        for name in PromptName.systemPrompts {
            let task = try bundled.template(named: name.rawValue)
            let direct = Digest.sha256Hex([preamble.id.description, preamble.body, task.id.description, task.body])
            #expect(try bundled.digest(name) == direct)
        }
        let summaryTemplate = try bundled.template(named: PromptName.summarizeThread.rawValue)
        let override = PromptOverride(revision: 2, baseVersion: summaryTemplate.id.version, body: "Custom task body.")
        let overridden = bundled.overriding([PromptName.summarizeThread.rawValue: override])
        let expectedOverridden = Digest.sha256Hex([
            preamble.id.description, preamble.body,
            try overridden.template(named: PromptName.summarizeThread.rawValue).id.description,
            "Custom task body.",
        ])
        #expect(try overridden.digest(.summarizeThread) == expectedOverridden)
        #expect(try overridden.digest(.summarizeThread) != bundled.digest(.summarizeThread))
    }
}

private final class CountingBudgetProvider: AIProvider {
    static let nonce = "Kb4Mp8Qr2Tv6"
    let id: AIProviderID
    let displayName = "Counting budget model"
    private let scripted: ScriptedProvider
    private let system = Mutex<[String]>([])
    private let trusted = Mutex<[String]>([])
    private let untrusted = Mutex<[String]>([])
    private let beforeCounting: @Sendable (String) async -> Void

    init(
        id: AIProviderID = .fake, capabilities: AICapabilities, responses: [FakeResponse],
        beforeCounting: @escaping @Sendable (String) async -> Void = { _ in }
    ) {
        self.id = id
        var caps = capabilities
        caps.tokenCounting = .exact
        self.scripted = ScriptedProvider(id: id, capabilities: caps, responses: responses)
        self.beforeCounting = beforeCounting
    }

    var requests: [AIRequest] { scripted.requests }
    var countedSystem: [String] { system.withLock { $0 } }
    var countedTrusted: [String] { trusted.withLock { $0 } }
    var countedUntrusted: [String] { untrusted.withLock { $0 } }

    static func exactCount(_ text: String) -> Int { text.utf8.count }

    func capabilities() async -> AICapabilities { await scripted.capabilities() }
    func availability() async -> AIAvailability { .available }
    func modelVersion() async -> String? { await scripted.modelVersion() }

    func countTokens(_ text: String) async -> Int {
        if text.hasPrefix("<email_data nonce=") {
            untrusted.withLock { $0.append(text) }
        } else if text.hasPrefix("<user_instruction") || text.hasPrefix("<context ") {
            trusted.withLock { $0.append(text) }
        } else {
            system.withLock { $0.append(text) }
        }
        await beforeCounting(text)
        return Self.exactCount(text)
    }

    func run(_ request: AIRequest) -> AsyncThrowingStream<AIEvent, Error> { scripted.run(request) }

    func makeFeatures(traces: (any AITraceSink)? = nil) -> DefaultAIFeatures {
        let ids = SequentialTraceIDs()
        return DefaultAIFeatures(
            registry: ProviderRegistry(providers: [self]), settings: { AISettings() }, prompts: PromptLibrary.standard,
            traces: traces, now: { fixedNow }, makeNonce: { Self.nonce }, makeTraceID: { ids.make() })
    }
}
