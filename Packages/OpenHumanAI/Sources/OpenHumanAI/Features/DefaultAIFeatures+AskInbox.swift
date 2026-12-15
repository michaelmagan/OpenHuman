import Foundation

extension DefaultAIFeatures {
    public func askInbox(_ question: String, candidates: [AIMessageInput]) -> AsyncThrowingStream<AskInboxEvent, Error> {
        eventStream { continuation in
            let candidates = Array(candidates.prefix(AIPolicy.askInboxMaxCandidates))
            let engine = try await self.resolveModel(
                .askInbox, trigger: .user, accountKeys: candidates.map(\.accountKey), threadKey: nil)
            let question = String(question.prefix(AIPolicy.userInstructionCharacterCap))
            let keywords = ExcerptWindow.keywords(in: question)
            let trusted = [
                TrustedPart(kind: .userQuestion, text: question), TrustedPart(kind: .today, text: self.today()),
            ]
            var started = false
            var emitted = false
            try await self.withOverflowRetry(emitted: { emitted }) { shrink in
                let nonce = self.makeNonce()
                let sizing = try await self.prepare(
                    .askInbox, engine: engine, nonce: nonce, trusted: trusted, untrusted: [],
                    output: .text(maxTokens: AIPolicy.generationMinimumOutputTokens), shrink: shrink)
                let limit = Int(Double(sizing.budget) * AIPolicy.askInboxInputBudgetFraction)
                let selection = try await self.askExcerptWidth(
                    candidates, keywords: keywords, engine: engine, nonce: nonce, limit: limit)
                var parts: [UntrustedPart]
                var included: Set<String>
                var untrustedTokens: Int
                if let allParts = selection.allParts, let allTokens = selection.allTokens {
                    parts = allParts
                    included = Set(candidates.map(\.messageKey))
                    untrustedTokens = allTokens
                } else {
                    parts = []
                    included = []
                    untrustedTokens = 0
                    for candidate in candidates {
                        try Task.checkCancellation()
                        let candidateParts = self.askParts(candidate, keywords: keywords, width: selection.width)
                        let candidateTokens = await engine.tokens(of: parts + candidateParts, nonce: nonce)
                        if candidateTokens <= limit {
                            parts += candidateParts
                            included.insert(candidate.messageKey)
                            untrustedTokens = candidateTokens
                        }
                    }
                }
                if parts.isEmpty, let first = candidates.first {
                    let alone = await engine.tokens(of: [self.senderPart(first)], nonce: nonce)
                    throw AIError.contextOverflow(counted: alone, limit: limit)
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
                var scaffolding = PromptScaffoldingFilter(nonce: nonce)
                var sources = SourcesLineFilter()
                var capper = StreamCapper(maxTokens: output.maxTokens)
                let outcome = try await self.run(prepared, engine: engine, untrustedTokens: used) { delta in
                    let shown = capper.accept(sources.feed(scaffolding.feed(delta)))
                    if !shown.isEmpty {
                        emitted = true
                        continuation.yield(.textDelta(shown))
                    }
                    return true
                }
                let tail = capper.accept(sources.feed(scaffolding.finish()) + sources.finish())
                if !tail.isEmpty { continuation.yield(.textDelta(tail)) }
                let citations = OutputGuard.filterCitations(sources.cited, allowed: included)
                continuation.yield(.citations(citations))
                // Why: the warning is about the emails searched, never about prompt text the model wrote back
                let suspicious = InjectionSignal.inSource(prepared.request.untrusted)
                var steps: [AITraceStep] = []
                if scaffolding.removedAny { steps.append(AITraceStep(.promptTagsRemoved)) }
                if outcome.text.range(of: SourcesLineFilter.marker, options: .caseInsensitive) != nil {
                    steps.append(AITraceStep(.sourcesLineRemoved))
                }
                if citations.count < sources.cited.count {
                    steps.append(AITraceStep(.citationsFiltered, detail: "\(sources.cited.count - citations.count)"))
                }
                if capper.truncated { steps.append(AITraceStep(.stoppedAtOutputLimit)) }
                if suspicious { steps.append(AITraceStep(.flaggedSuspicious)) }
                await self.amendTrace(prepared, finalText: capper.text, steps: steps)
                continuation.yield(.completed(outcome.report(suspicious: suspicious, truncated: capper.truncated)))
            }
        }
    }

    func askParts(_ candidate: AIMessageInput, keywords: [String], width: Int) -> [UntrustedPart] {
        var parts: [UntrustedPart] = []
        if let subject = candidate.subject, !subject.isEmpty {
            parts.append(
                UntrustedPart(kind: .subject, id: candidate.messageKey, text: String(subject.prefix(AIPolicy.subjectCharacterCap))))
        }
        parts.append(senderPart(candidate))
        parts.append(
            UntrustedPart(kind: .excerpt, id: candidate.messageKey,
                          text: ExcerptWindow.best(in: candidate.bodyText, keywords: keywords, width: width),
                          date: candidate.date))
        return parts
    }

    func askExcerptWidth(_ candidates: [AIMessageInput], keywords: [String], engine: Engine, nonce: String, limit: Int)
        async throws -> (width: Int, allParts: [UntrustedPart]?, allTokens: Int?)
    {
        try Task.checkCancellation()
        let floor = AIPolicy.askInboxExcerptCharacters
        guard !candidates.isEmpty else { return (floor, [], 0) }
        func measure(_ width: Int) async throws -> (parts: [UntrustedPart], tokens: Int)? {
            try Task.checkCancellation()
            let parts = candidates.flatMap { askParts($0, keywords: keywords, width: width) }
            let tokens = await engine.tokens(of: parts, nonce: nonce)
            try Task.checkCancellation()
            return tokens <= limit ? (parts, tokens) : nil
        }
        let longest = candidates.map(\.bodyText.count).max() ?? 0
        guard longest > floor else {
            if let fit = try await measure(floor) { return (floor, fit.parts, fit.tokens) }
            return (floor, nil, nil)
        }
        if let fit = try await measure(longest) { return (longest, fit.parts, fit.tokens) }
        guard var best = try await measure(floor) else { return (floor, nil, nil) }
        var low = floor
        var high = longest
        while high - low > AIPolicy.askInboxExcerptStep {
            let middle = (low + high) / 2
            if let fit = try await measure(middle) {
                low = middle
                best = fit
            } else {
                high = middle
            }
        }
        return (low, best.parts, best.tokens)
    }
}
