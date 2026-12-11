import Foundation
import Testing
@testable import OpenHumanAI
@testable import OpenHumanAITesting

struct ThreadLineTests {
    @Test func theAnswerBecomesOneCleanSentenceOfAtMost14Words() {
        #expect(OutputGuard.threadLine("Dana and Robin move their launch review to Thursday.")
                == "Dana and Robin move their launch review to Thursday.")
        #expect(OutputGuard.threadLine("**\"Sam asks Robin for the budget numbers.\"** Then more.\nSecond line")
                == "Sam asks Robin for the budget numbers.")
        let long = (1...30).map { "word\($0)" }.joined(separator: " ")
        let cut = OutputGuard.threadLine(long)
        #expect(cut?.split(separator: " ").count == AIPolicy.threadLineWords)
        #expect(cut?.hasSuffix(".") == true)
        #expect(OutputGuard.threadLine("  \n  ") == nil)
        #expect(OutputGuard.threadLine("- Dana shares the venue options") == "Dana shares the venue options.")
    }

    @Test func theLinePromptIsAnOnDeviceSummaryTask() {
        #expect(PromptName.summarizeLine.task == .summarize)
        #expect(PromptName.summarizeLine.rawValue == "summarize.line")
    }

    @Test func theLinePromptNeverTurnsBulkMailIntoAConversation() throws {
        let template = try PromptLibrary.standard.template(named: PromptName.summarizeLine.rawValue)
        #expect(template.id.version == 3)
        #expect(template.body.contains("is not a conversation: never write that people discuss, talk or chat"))
        #expect(template.body.contains("name the sender and say what it is about"))
    }

    @Test(arguments: [3, 1])
    func countsEachRenderedCandidateOnceAndTracesTheRetainedInput(retained: Int) async throws {
        let provider = CountingSummaryProvider(inputCap: retained == 3 ? 32_000 : 700)
        let sink = RecordingTraceSink()
        let features = provider.makeFeatures(traces: sink)
        var thread = SyntheticThreads.short()
        let longBody = String(repeating: "x", count: AIPolicy.threadLineMessageCharacters)
        thread.messages[0].bodyText = longBody + "x"
        thread.messages[1].bodyText = String(repeating: "y", count: 300)
        thread.messages[2].bodyText = String(repeating: "z", count: 300)

        let line = try await features.summarizeLine(thread)
        let request = try #require(provider.requests.first)
        #expect(provider.requests.count == 1)
        #expect(line.text == "The review is on Thursday.")
        let expectedIDs = [thread.threadKey] + thread.messages.suffix(retained).flatMap { [$0.messageKey, $0.messageKey] }
        #expect(request.untrusted.map(\.id) == expectedIDs)

        let bodies = [longBody + "\n" + AIPolicy.truncationMarker, thread.messages[1].bodyText, thread.messages[2].bodyText]
        let parts = zip(thread.messages, bodies).flatMap { message, body in
            [features.senderPart(message), features.bodyPart(message, text: body)]
        }
        let expectedCandidates = (retained...3).reversed().map { count in
            Untrusted.render([features.subjectPart(thread)] + parts.suffix(count * 2), nonce: request.nonce)
        }
        #expect(provider.countedInputs == expectedCandidates)
        #expect(request.renderedInput() == expectedCandidates.last)
        let trace = try #require(await sink.traces.first)
        #expect(trace.id == line.traceID)
        #expect(trace.inputParts.compactMap(\.id) == expectedIDs)
        #expect(trace.countedInputTokens == request.system.utf8.count + request.renderedInput().utf8.count)
    }

    @Test func reportsOverflowForTheNewestMessageAfterRetry() async throws {
        let provider = CountingSummaryProvider(inputCap: 100)
        let features = provider.makeFeatures()
        let thread = SyntheticThreads.short()
        let newest = try #require(thread.messages.last)
        let candidate = Untrusted.render(
            [features.subjectPart(thread), features.senderPart(newest), features.bodyPart(newest, text: newest.bodyText)],
            nonce: CountingSummaryProvider.nonce)

        let error = await aiError { _ = try await features.summarizeLine(thread) }
        #expect(error == .contextOverflow(counted: candidate.utf8.count, limit: 75))
        #expect(provider.countedInputs.filter { $0 == candidate }.count == 2)
        #expect(provider.requests.isEmpty)
    }
}
