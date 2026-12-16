import Foundation

extension DefaultAIFeatures {
    public static let maxStyleExamples = 3
    public static let styleExampleCharacters = 600

    public func rewriteEvents(_ text: String, instruction: String, context: AIThreadInput?)
        -> AsyncThrowingStream<RewriteEvent, Error>
    {
        eventStream { continuation in
            let engine = try await self.resolveModel(
                .rewrite, trigger: .user, accountKeys: [context?.accountKey], threadKey: context?.threadKey)
            let writing = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let promptName: PromptName = writing ? .composeWrite : .rewrite
            var summary: UntrustedPart?
            if let context, !context.messages.isEmpty, let key = self.threadSummaryKey(context, engine: engine),
                let hit = await self.cache.get(key), case .text(let text) = hit.payload
            {
                summary = UntrustedPart(kind: .summary, id: context.threadKey, text: text)
            }
            let draft = writing ? [] : [UntrustedPart(kind: .draft, id: "draft", text: text)]
            let preferences = engine.settings.userPreferencesText.map { [TrustedPart(kind: .userPreferences, text: $0)] }
            let trusted = [
                TrustedPart(kind: .userInstruction, text: String(instruction.prefix(AIPolicy.userInstructionCharacterCap)))
            ] + (preferences ?? [])
            let styleParts = Self.styleParts(context?.styleExamples ?? [], dataLocation: engine.capabilities.dataLocation)
            var started = false
            var emitted = false
            var shownSoFar = ""
            let original = writing ? nil : text
            try await self.withOverflowRetry(emitted: { emitted }) { shrink in
                for attempt in 0..<Self.writingAttempts {
                    let nonce = self.makeNonce()
                    let sizing = try await self.prepare(
                        promptName, engine: engine, nonce: nonce, trusted: trusted, untrusted: draft,
                        output: .text(maxTokens: AIPolicy.generationMinimumOutputTokens), shrink: shrink)
                    let limit = Int(Double(sizing.budget) * AIPolicy.rewriteSelectionBudgetFraction)
                    let draftShare = await engine.tokens(of: draft, nonce: nonce)
                    guard draftShare <= limit else { throw AIError.contextOverflow(counted: draftShare, limit: limit) }
                    let conversation = await self.conversationParts(
                        context, summary: summary, after: draft, tailTokens: draftShare, engine: engine, nonce: nonce,
                        limit: limit)
                    var parts = conversation.parts + draft
                    var untrustedTokens = conversation.totalTokens
                    for example in styleParts {
                        let candidate = parts + [example]
                        let candidateTokens = await engine.tokens(of: candidate, nonce: nonce)
                        if candidateTokens <= sizing.budget {
                            parts = candidate
                            untrustedTokens = candidateTokens
                        }
                    }
                    let inputTokens = sizing.fixedTokens + untrustedTokens
                    let output = OutputSpec.text(
                        maxTokens: AIPolicy.generationOutputBudget(
                            contextTokens: engine.capabilities.contextTokens, inputTokens: inputTokens))
                    let prepared = try self.rebudget(sizing, engine: engine, untrusted: parts, output: output, shrink: 1)
                    let used = try self.checkFits(untrustedTokens, budget: prepared.budget)
                    if !started {
                        continuation.yield(.started(engine.provenance(prepared)))
                        started = true
                    }
                    var echo = EchoStartGate()
                    var scaffolding = PromptScaffoldingFilter(nonce: nonce)
                    var head = FramingHeadGate(original: original)
                    var capper = StreamCapper(maxTokens: output.maxTokens)
                    let outcome = try await self.run(prepared, engine: engine, untrustedTokens: used) { delta in
                        let shown = capper.accept(head.feed(scaffolding.feed(echo.feed(delta))))
                        if !shown.isEmpty {
                            emitted = true
                            shownSoFar += shown
                            continuation.yield(.textDelta(shown))
                        }
                        return !capper.truncated
                    }
                    let tail = capper.accept(head.feed(scaffolding.feed(echo.finish()) + scaffolding.finish()) + head.finish())
                    if !tail.isEmpty {
                        shownSoFar += tail
                        continuation.yield(.textDelta(tail))
                    }
                    let cleaned = GeneratedTextCleaner.clean(outcome.text, nonce: nonce, original: original)
                    let retrying = cleaned.needsRetry && attempt + 1 < Self.writingAttempts
                    // Why: the warning is about the email the model read, never about what the model wrote back
                    let suspicious = InjectionSignal.inSource(parts)
                    var steps = conversation.steps
                    if scaffolding.removedAny || cleaned.echoedPrompt { steps.append(AITraceStep(.promptTagsRemoved)) }
                    if head.removedAny || cleaned.removedFraming { steps.append(AITraceStep(.promptLabelsRemoved)) }
                    if retrying { steps.append(AITraceStep(.retriedAfterPromptEcho)) }
                    if suspicious { steps.append(AITraceStep(.flaggedSuspicious)) }
                    let final: String
                    if cleaned.needsRetry {
                        final = ""
                    } else if capper.truncated {
                        final = shownSoFar
                    } else {
                        final = cleaned.text
                    }
                    if final != shownSoFar {
                        continuation.yield(.replaced(final))
                        shownSoFar = final
                    }
                    await self.amendTrace(prepared, finalText: final, steps: steps)
                    if retrying { continue }
                    continuation.yield(.completed(outcome.report(suspicious: suspicious, truncated: capper.truncated)))
                    return
                }
            }
        }
    }

    /// A written answer that came back empty or as a copy of the request is asked for once more.
    static let writingAttempts = 2

    func conversationParts(
        _ thread: AIThreadInput?, summary: UntrustedPart?, after tail: [UntrustedPart], tailTokens: Int, engine: Engine,
        nonce: String, limit: Int
    ) async -> (parts: [UntrustedPart], steps: [AITraceStep], totalTokens: Int) {
        guard let thread, !thread.messages.isEmpty else { return ([], [], tailTokens) }
        let subject = thread.subject.isEmpty ? [] : [subjectPart(thread)]
        func pair(_ message: AIMessageInput, _ body: String) -> [UntrustedPart] {
            [senderPart(message), bodyPart(message, text: body)]
        }
        let whole = subject + thread.messages.flatMap { pair($0, cappedBody($0)) }
        let wholeTokens = await engine.tokens(of: whole + tail, nonce: nonce)
        if wholeTokens <= limit { return (whole, [], wholeTokens) }

        var head = subject
        var headTokens: Int?
        var steps = [AITraceStep(.conversationShortened)]
        if let summary {
            let withSummary = await engine.tokens(of: subject + [summary] + tail, nonce: nonce)
            if withSummary <= limit {
                head.append(summary)
                headTokens = withSummary
                steps.append(AITraceStep(.summaryUsedForConversation))
            }
        }
        var acceptedTokens: Int
        if let headTokens {
            acceptedTokens = headTokens
        } else if !head.isEmpty {
            let subjectTokens = await engine.tokens(of: head + tail, nonce: nonce)
            if subjectTokens > limit {
                head = []
                acceptedTokens = tailTokens
            } else {
                acceptedTokens = subjectTokens
            }
        } else {
            acceptedTokens = tailTokens
        }
        var newestFirst: [[UntrustedPart]] = []
        func assembled(_ pairs: [[UntrustedPart]]) -> [UntrustedPart] { head + pairs.reversed().flatMap { $0 } }
        for message in thread.messages.reversed() {
            let candidate = pair(message, cappedBody(message))
            let candidateTokens = await engine.tokens(of: assembled(newestFirst + [candidate]) + tail, nonce: nonce)
            if candidateTokens <= limit {
                newestFirst.append(candidate)
                acceptedTokens = candidateTokens
                continue
            }
            if newestFirst.isEmpty {
                let kept = newestFirst
                let body = try? await Chunker.truncate(cappedBody(message)) { text in
                    await engine.tokens(of: assembled(kept + [pair(message, text)]) + tail, nonce: nonce) <= limit
                }
                if let body, body != AIPolicy.truncationMarker {
                    let truncatedTokens = await engine.tokens(of: assembled([pair(message, body)]) + tail, nonce: nonce)
                    if truncatedTokens <= limit {
                        newestFirst.append(pair(message, body))
                        acceptedTokens = truncatedTokens
                    }
                }
            }
            break
        }
        let kept = newestFirst.count
        steps[0].detail = "\(kept) of \(thread.messages.count) messages"
        return (assembled(newestFirst), steps, acceptedTokens)
    }

    static func styleParts(_ examples: [String], dataLocation: AIDataLocation) -> [UntrustedPart] {
        guard dataLocation == .onDevice else { return [] }
        let kept = examples.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return kept.prefix(maxStyleExamples).enumerated().map { index, example in
            UntrustedPart(kind: .styleExample, id: "style-\(index + 1)", text: String(example.prefix(styleExampleCharacters)))
        }
    }
}
