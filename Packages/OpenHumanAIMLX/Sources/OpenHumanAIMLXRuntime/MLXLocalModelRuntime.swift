import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import OpenHumanAI
import OpenHumanAIMLX
import OpenHumanAIModelStore

public struct MLXLocalModelRuntime: LocalModelRuntime {
    public struct Limits: Sendable, Hashable {
        public var cacheLimitBytes: Int
        public var maxKVTokens: Int

        public var writingKVTokens: Int

        public init(cacheLimitBytes: Int = 64 * 1_048_576, maxKVTokens: Int = 4_096,
                    writingKVTokens: Int = LocalWritingModels.contextTokens) {
            self.cacheLimitBytes = cacheLimitBytes
            self.maxKVTokens = maxKVTokens
            self.writingKVTokens = writingKVTokens
        }
    }

    public let limits: Limits
    let gate: MLXWorkGate

    public init(limits: Limits = Limits()) { self.init(limits: limits, gate: .shared) }

    init(limits: Limits, gate: MLXWorkGate) {
        self.limits = limits
        self.gate = gate
    }

    /// Loads under the process-wide MLX permit, queued by the current `AISchedulingHint`. The permit serializes
    /// cold loads; it does not decide which providers keep a model resident.
    public func load(modelDirectory: URL, manifest: ModelManifest) async throws -> any LocalModelSession {
        let gate = self.gate
        let limits = self.limits
        return try await gate.withPermit(AISchedulingHint.current) { () async throws -> any LocalModelSession in
            try Task.checkCancellation()
            let bridge: any MLXLMCommon.Tokenizer
            let count: @Sendable (String) -> Int
            let isGemma = LocalWritingModels.all.contains { $0.id == manifest.id }
            let maxKVTokens = isGemma ? min(limits.writingKVTokens, LocalWritingModels.contextTokens) : limits.maxKVTokens
            let url = modelDirectory.appendingPathComponent("tokenizer.json")
            if isGemma {
                let tokenizer = try GemmaTokenizer(data: Data(contentsOf: url))
                bridge = GemmaBridge(base: tokenizer)
                count = { tokenizer.encode($0).count }
            } else {
                guard let tokenizer = try? ByteLevelBPETokenizer(contentsOf: url, eosToken: Qwen3ChatTemplate.eosToken) else {
                    throw AIError.providerFailed("The classifier model's tokenizer could not be read.")
                }
                bridge = MLXTokenizerBridge(base: tokenizer)
                count = { tokenizer.encode($0, allowSpecialTokens: false).count }
            }
            try Task.checkCancellation()
            Memory.cacheLimit = limits.cacheLimitBytes
            let container: ModelContainer
            do {
                container = try await LLMModelFactory.shared.loadContainer(
                    from: modelDirectory, using: FixedTokenizerLoader(tokenizer: bridge))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw AIError.providerFailed("The local model could not be loaded (\(type(of: error))).")
            }
            return MLXLocalModelSession(
                container: container, gate: gate, count: count,
                contextSize: isGemma ? maxKVTokens : manifest.declaredContextTokens, maxKVTokens: maxKVTokens,
                enforceBudget: isGemma)
        }
    }
}

final class MLXLocalModelSession: LocalModelSession {
    private let slot: MLXSessionSlot<ModelContainer>
    private let gate: MLXWorkGate
    private let count: @Sendable (String) -> Int
    private let enforceBudget: Bool
    let contextSize: Int?
    private let maxKVTokens: Int

    init(container: ModelContainer, gate: MLXWorkGate, count: @escaping @Sendable (String) -> Int, contextSize: Int?,
         maxKVTokens: Int, enforceBudget: Bool) {
        self.slot = MLXSessionSlot(container)
        self.gate = gate
        self.count = count
        self.enforceBudget = enforceBudget
        self.contextSize = contextSize
        self.maxKVTokens = maxKVTokens
    }

    func countTokens(_ text: String) async -> Int? { count(text) }

    /// Generates under the process-wide MLX permit, queued by the current `AISchedulingHint`.
    ///
    /// The container is borrowed only after admission. The permit is held from input preparation until the
    /// native worker task returns, also when the consumer stops early or the request is cancelled.
    func generate(system: String, input: String, maxTokens: Int, temperature: Double?) -> AsyncThrowingStream<String, Error> {
        let maxKV = maxKVTokens
        let enforceBudget = self.enforceBudget
        return MLXGeneration.stream(
            gate: gate, hint: AISchedulingHint.current, slot: slot,
            start: { (container: ModelContainer) async throws -> (AsyncStream<Generation>, Task<Void, Never>) in
                try Task.checkCancellation()
                let userInput = UserInput(chat: [.system(system), .user(input)])
                let prepared = try await container.prepare(input: userInput)
                if enforceBudget {
                    let used = prepared.text.tokens.size + maxTokens
                    guard used <= maxKV else { throw AIError.contextOverflow(counted: used, limit: maxKV) }
                }
                try Task.checkCancellation()
                let parameters = GenerateParameters(
                    maxTokens: maxTokens, maxKVSize: maxKV, temperature: Float(temperature ?? 0))
                return try await container.perform(nonSendable: prepared) { context, lmInput in
                    let iterator = try TokenIterator(input: lmInput, model: context.model, parameters: parameters)
                    return MLXLMCommon.generateTask(
                        promptTokenCount: lmInput.text.tokens.size, modelConfiguration: context.configuration,
                        tokenizer: context.tokenizer, iterator: iterator, toolCallPolicy: parameters.toolCallPolicy)
                }
            },
            classify: { (generation: Generation) in MLXLocalModelSession.workerEvent(generation) })
    }

    static func workerEvent(_ generation: Generation) -> MLXWorkerEvent? {
        switch generation {
        case .chunk(let text): return .chunk(text)
        case .info(let info): return info.stopReason == .cancelled ? .cancelled : nil
        default: return nil
        }
    }

    /// Releases the model under the permit, then clears MLX's cached buffers. Only unload clears the cache, so
    /// warm generations keep reusing allocator buffers.
    func unload() async {
        await slot.unload(gate: gate) { Memory.clearCache() }
    }
}

struct FixedTokenizerLoader: TokenizerLoader {
    let tokenizer: any MLXLMCommon.Tokenizer
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer { tokenizer }
}

struct MLXTokenizerBridge: MLXLMCommon.Tokenizer {
    let base: ByteLevelBPETokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { base.encode(text, allowSpecialTokens: true) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        base.decode(tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { base.id(for: token) }
    func convertIdToToken(_ id: Int) -> String? { base.token(for: id) }
    var bosToken: String? { nil }
    var eosToken: String? { base.eosToken }
    var unknownToken: String? { nil }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        let turns = messages.compactMap { message -> (role: String, content: String)? in
            guard let role = message["role"] as? String, role == "system" || role == "user",
                  let content = message["content"] as? String else { return nil }
            return (role, content)
        }
        return try Qwen3ChatTemplate.encode(turns, tokenizer: base)
    }
}

private struct GemmaBridge: MLXLMCommon.Tokenizer {
    let base: GemmaTokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { base.encode(text) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { base.decode(tokenIds, skipSpecial: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { base.id(for: token) }
    func convertIdToToken(_ id: Int) -> String? { base.piece(for: id) }
    var bosToken: String? { "<bos>" }
    var eosToken: String? { "<eos>" }
    var unknownToken: String? { "<unk>" }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        guard messages.count == 2, messages[0]["role"] as? String == "system",
              messages[1]["role"] as? String == "user", let system = messages[0]["content"] as? String,
              let user = messages[1]["content"] as? String else {
            throw AIError.providerFailed("Unsupported conversation format.")
        }
        return base.chat(system: system, user: user)
    }
}
