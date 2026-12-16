import CryptoKit
import Foundation
import Testing

@testable import OpenHumanAI
@testable import OpenHumanAIMLX
@testable import OpenHumanAIModelStore
@testable import OpenHumanAITesting

final class InMemoryTransport: DownloadTransport, @unchecked Sendable {
    let body: Data
    init(body: Data) { self.body = body }

    func fetch(url: URL, to destination: URL, resumeFrom offset: Int64, maxBytes: Int64, progress: @Sendable (Int64) -> Void) async throws {
        try body.write(to: destination)
        progress(Int64(body.count))
    }
}

final class FakeRuntime: LocalModelRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var _loads = 0
    private var _unloads = 0
    let contextSize: Int?
    let answer: @Sendable (String, String) -> String

    init(contextSize: Int? = 8192, answer: @escaping @Sendable (String, String) -> String = { _, _ in "A fake answer." }) {
        self.contextSize = contextSize
        self.answer = answer
    }

    var loads: Int { lock.withLock { _loads } }
    var unloads: Int { lock.withLock { _unloads } }
    fileprivate func recordUnload() { lock.withLock { _unloads += 1 } }

    func load(modelDirectory: URL, manifest: ModelManifest) async throws -> any LocalModelSession {
        lock.withLock { _loads += 1 }
        return FakeSession(owner: self)
    }
}

struct FakeSession: LocalModelSession {
    let owner: FakeRuntime
    var contextSize: Int? { owner.contextSize }
    func countTokens(_ text: String) async -> Int? { text.split(separator: " ").count }
    func generate(system: String, input: String, maxTokens: Int, temperature: Double?) -> AsyncThrowingStream<String, Error> {
        let text = owner.answer(system, input)
        return AsyncThrowingStream { continuation in
            for piece in text.split(separator: " ", omittingEmptySubsequences: false) { continuation.yield(String(piece) + " ") }
            continuation.finish()
        }
    }
    func unload() async { owner.recordUnload() }
}

func makeManifest(id: String = "tiny-test", declaredContext: Int? = 2048) -> (ModelManifest, Data) {
    let body = Data("fake weights".utf8)
    let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    let manifest = ModelManifest(
        id: id, displayName: "Tiny test model", sourceURL: URL(string: "https://models.example.test/\(id)")!,
        revision: "rev1", files: [.init(path: "w.bin", url: URL(string: "https://models.example.test/\(id)/w.bin")!, sizeBytes: Int64(body.count), sha256: digest)],
        license: "test", format: .mlx, declaredContextTokens: declaredContext)
    return (manifest, body)
}

func makeRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("mlx-test-\(UUID().uuidString)") }

func installed(_ manifest: ModelManifest, _ body: Data, root: URL) async -> ModelStore {
    let store = ModelStore(rootDirectory: root, transport: InMemoryTransport(body: body), freeSpace: { _ in 100 << 30 })
    for await _ in await store.download(manifest, confirmedSizeBytes: manifest.totalBytes) {}
    return store
}

func collectText(_ stream: AsyncThrowingStream<AIEvent, Error>) async throws -> String {
    var text = ""
    for try await event in stream { if case .textDelta(let delta) = event { text += delta } }
    return text
}

func sampleRequest() -> AIRequest {
    AIRequest(
        task: .summarize, promptID: PromptID("summarize.thread", version: 1), system: "Summarize.", trusted: [],
        untrusted: [UntrustedPart(kind: .emailBody, id: "m1", text: "Synthetic text.")], output: .text(maxTokens: 50),
        nonce: "Ab12Cd34Ef56")
}

@Suite struct LocalModelProviderTests {
    @Test func availabilityFollowsTheStoreAndTheOptIn() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest()
        let store = ModelStore(rootDirectory: root, transport: InMemoryTransport(body: body), freeSpace: { _ in 100 << 30 })
        let enabled = Flag(false)
        let provider = LocalModelProvider(manifest: manifest, store: store, runtime: FakeRuntime(), allowsModelLoading: { enabled.value })
        #expect(provider.id == "local.tiny-test")
        #expect(await provider.availability() == .unavailable(reason: .modelNotDownloaded(sizeBytes: Int64(body.count))))

        for await _ in await store.download(manifest, confirmedSizeBytes: manifest.totalBytes) {}
        #expect(await provider.availability() == .unavailable(reason: .disabledBySettings))
        enabled.value = true
        #expect(await provider.availability() == .available)
        #expect(await provider.modelVersion() == "tiny-test@rev1")
    }

    @Test func nothingLoadsWithoutTheExplicitOptIn() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest()
        let store = await installed(manifest, body, root: root)
        let runtime = FakeRuntime()
        let provider = LocalModelProvider(manifest: manifest, store: store, runtime: runtime)
        await #expect(throws: AIError.unavailable(.disabledBySettings)) { _ = try await collectText(provider.run(sampleRequest())) }
        #expect(runtime.loads == 0)
        #expect(await !provider.isLoaded)
    }

    @Test func theDefaultRuntimeNeverLoadsAnything() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest()
        let store = await installed(manifest, body, root: root)
        let provider = LocalModelProvider(
            manifest: manifest, store: store, allowsModelLoading: { true },
            residency: ModelResidencyCoordinator())
        await #expect(throws: AIError.unavailable(.other("This build does not include the local model runtime"))) {
            _ = try await collectText(provider.run(sampleRequest()))
        }
    }

    @Test func loadsLazilyOnceAndStreams() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest()
        let store = await installed(manifest, body, root: root)
        let runtime = FakeRuntime(answer: { system, input in "SYS[\(system)] IN[\(input.contains("Synthetic text.") ? "ok" : "missing")]" })
        let provider = LocalModelProvider(
            manifest: manifest, store: store, runtime: runtime, allowsModelLoading: { true },
            residency: ModelResidencyCoordinator())
        #expect(runtime.loads == 0)
        let first = try await collectText(provider.run(sampleRequest()))
        #expect(first.contains("SYS[Summarize.]"))
        #expect(first.contains("IN[ok]"))
        _ = try await collectText(provider.run(sampleRequest()))
        #expect(runtime.loads == 1)
        #expect(await provider.isLoaded)
    }

    @Test func contextSizeComesFromTheRuntimeAndTheManifestIsOnlyAFallback() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest(declaredContext: 2048)
        let store = await installed(manifest, body, root: root)
        let runtime = FakeRuntime(contextSize: 16_384)
        let provider = LocalModelProvider(
            manifest: manifest, store: store, runtime: runtime, allowsModelLoading: { true },
            residency: ModelResidencyCoordinator())
        #expect(await provider.capabilities().contextTokens == 2048)
        #expect(await provider.capabilities().tokenCounting == .heuristic)
        _ = try await collectText(provider.run(sampleRequest()))
        #expect(await provider.capabilities().contextTokens == 16_384)
        #expect(await provider.capabilities().tokenCounting == .exact)
        #expect(await provider.countTokens("one two three") == 3)
        #expect(await provider.capabilities().dataLocation == .onDevice)
    }

    @Test func memoryPressureUnloadsTheModel() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest()
        let store = await installed(manifest, body, root: root)
        let runtime = FakeRuntime()
        let provider = LocalModelProvider(
            manifest: manifest, store: store, runtime: runtime, allowsModelLoading: { true },
            residency: ModelResidencyCoordinator())
        _ = try await collectText(provider.run(sampleRequest()))
        #expect(await provider.isLoaded)
        await provider.handleMemoryPressure()
        #expect(await !provider.isLoaded)
        #expect(runtime.unloads == 1)
        _ = try await collectText(provider.run(sampleRequest()))
        #expect(runtime.loads == 2)
    }

    @Test func anIdleModelUnloadsAfterTheTimeout() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest()
        let store = await installed(manifest, body, root: root)
        let runtime = FakeRuntime()
        let sleeper = Hold<Void>()
        let provider = LocalModelProvider(
            manifest: manifest, store: store, runtime: runtime, allowsModelLoading: { true }, idleTimeout: .milliseconds(150),
            residency: ModelResidencyCoordinator(), sleep: { _ in await sleeper.park() })
        _ = try await collectText(provider.run(sampleRequest()))
        await sleeper.waitForArrivals(1)
        #expect(runtime.unloads == 0)
        sleeper.release(())
        #expect(await eventually { runtime.unloads == 1 })
        #expect(await !provider.isLoaded)
    }

    @Test func theDefaultIdleTimeoutIsOneMinute() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest()
        let store = await installed(manifest, body, root: root)
        let provider = LocalModelProvider(manifest: manifest, store: store)
        #expect(await provider.holder.idleTimeout == .seconds(60))
        #expect(provider.residency === ModelResidencyCoordinator.shared)
    }

    @Test func theMemoryPressureSourceCanBeStartedAndDropped() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, body) = makeManifest()
        let store = await installed(manifest, body, root: root)
        let provider = LocalModelProvider(
            manifest: manifest, store: store, runtime: FakeRuntime(), allowsModelLoading: { true },
            residency: ModelResidencyCoordinator())
        provider.startMonitoringMemoryPressure()
        provider.startMonitoringMemoryPressure()
    }
}

struct ScriptedLoadFailure: Error, Equatable {}

final class Hold<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var parked: [CheckedContinuation<Value, Never>] = []
    private var buffered: [Value] = []
    private var arrived = 0
    private var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func park() async -> Value {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
            let (ready, value): ([CheckedContinuation<Void, Never>], Value?) = lock.withLock {
                arrived += 1
                let count = arrived
                let ready = watchers.filter { $0.count <= count }.map(\.continuation)
                watchers.removeAll { $0.count <= count }
                if buffered.isEmpty {
                    parked.append(continuation)
                    return (ready, nil)
                }
                return (ready, buffered.removeFirst())
            }
            if let value { continuation.resume(returning: value) }
            for watcher in ready { watcher.resume() }
        }
    }

    func release(_ value: Value) {
        let waiter: CheckedContinuation<Value, Never>? = lock.withLock {
            if parked.isEmpty {
                buffered.append(value)
                return nil
            }
            return parked.removeFirst()
        }
        waiter?.resume(returning: value)
    }

    func waitForArrivals(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready: Bool = lock.withLock {
                if arrived >= count { return true }
                watchers.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

final class ScriptedRuntime: LocalModelRuntime, @unchecked Sendable {
    let loadGate = Hold<Bool>()
    let streamGate = Hold<Void>()
    let unloadGate = Hold<Void>()
    private let lock = NSLock()
    private var _loads = 0
    private var _generations = 0
    private var _unloads = 0
    private var _holdLoads: Bool
    private var _holdStreams: Bool
    private var _holdUnloads: Bool

    init(holdLoads: Bool = false, holdStreams: Bool = false, holdUnloads: Bool = false) {
        _holdLoads = holdLoads
        _holdStreams = holdStreams
        _holdUnloads = holdUnloads
    }

    var loads: Int { lock.withLock { _loads } }
    var generations: Int { lock.withLock { _generations } }
    var unloads: Int { lock.withLock { _unloads } }
    var holdStreams: Bool {
        get { lock.withLock { _holdStreams } }
        set { lock.withLock { _holdStreams = newValue } }
    }

    fileprivate func beginGeneration() -> Bool {
        lock.withLock {
            _generations += 1
            return _holdStreams
        }
    }

    fileprivate func beginUnload() -> Bool {
        lock.withLock {
            _unloads += 1
            return _holdUnloads
        }
    }

    func load(modelDirectory: URL, manifest: ModelManifest) async throws -> any LocalModelSession {
        let held = lock.withLock {
            _loads += 1
            return _holdLoads
        }
        if held {
            let succeeds = await loadGate.park()
            guard succeeds else { throw ScriptedLoadFailure() }
        }
        return ScriptedSession(owner: self)
    }
}

struct ScriptedSession: LocalModelSession {
    let owner: ScriptedRuntime
    var contextSize: Int? { 4_096 }
    func countTokens(_ text: String) async -> Int? { text.split(separator: " ").count }
    func generate(system: String, input: String, maxTokens: Int, temperature: Double?) -> AsyncThrowingStream<String, Error> {
        let held = owner.beginGeneration()
        let gate = owner.streamGate
        return AsyncThrowingStream { continuation in
            let task = Task {
                if held { await gate.park() }
                continuation.yield("scripted answer")
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func unload() async {
        if owner.beginUnload() { await owner.unloadGate.park() }
    }
}

let neverWakes: SessionHolder.Sleeper = { _ in throw CancellationError() }

func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<100_000 {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}

func scriptedProvider(
    _ runtime: ScriptedRuntime, root: URL, id: String = "tiny-test", enabled: Flag = Flag(true),
    residency: ModelResidencyCoordinator = ModelResidencyCoordinator(), sleep: @escaping SessionHolder.Sleeper = neverWakes
) async -> LocalModelProvider {
    let (manifest, body) = makeManifest(id: id)
    let store = await installed(manifest, body, root: root)
    return LocalModelProvider(
        manifest: manifest, store: store, runtime: runtime, allowsModelLoading: { enabled.value }, idleTimeout: .seconds(60),
        residency: residency, sleep: sleep)
}

func startRun(_ provider: LocalModelProvider) -> Task<String, Error> {
    Task { try await collectText(provider.run(sampleRequest())) }
}

@Suite struct LocalModelEvictionTests {
    @Test func coldRequestsJoinOneLoadAndACancelledJoinerLeavesItForTheOthers() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime(holdLoads: true)
        let provider = await scriptedProvider(runtime, root: root)
        let first = startRun(provider)
        await runtime.loadGate.waitForArrivals(1)
        let second = startRun(provider)
        #expect(await eventually { await provider.holder.acquirersWaitingForLoad == 2 })
        first.cancel()
        _ = await first.result
        runtime.loadGate.release(true)
        #expect(try await second.value == "scripted answer")
        #expect(await eventually { await provider.holder.acquirersWaitingForLoad == 0 })
        #expect(runtime.loads == 1)
        #expect(runtime.generations == 1)
        #expect(await provider.holder.activeLeases == 0)
        #expect(await provider.isLoaded)
    }

    @Test func aFailedLoadIsClearedOnceAndTheNextRequestLoadsAgain() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime(holdLoads: true)
        let provider = await scriptedProvider(runtime, root: root)
        let first = startRun(provider)
        await runtime.loadGate.waitForArrivals(1)
        let second = startRun(provider)
        #expect(await eventually { await provider.holder.acquirersWaitingForLoad == 2 })
        runtime.loadGate.release(false)
        await #expect(throws: ScriptedLoadFailure.self) { try await first.value }
        await #expect(throws: ScriptedLoadFailure.self) { try await second.value }
        #expect(runtime.loads == 1)
        #expect(await !provider.isLoaded)
        runtime.loadGate.release(true)
        #expect(try await collectText(provider.run(sampleRequest())) == "scripted answer")
        #expect(runtime.loads == 2)
    }

    @Test func criticalPressureDuringALoadDisposesTheLateSessionAndBlocksNewLoads() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime(holdLoads: true, holdUnloads: true)
        let provider = await scriptedProvider(runtime, root: root)
        let first = startRun(provider)
        await runtime.loadGate.waitForArrivals(1)
        let pressure = Task { await provider.handleMemoryPressure(critical: true) }
        #expect(await eventually { await provider.holder.isEvicting })
        runtime.loadGate.release(true)
        await runtime.unloadGate.waitForArrivals(1)
        await #expect(throws: SessionHolder.unloadingError) { try await collectText(provider.run(sampleRequest())) }
        #expect(runtime.loads == 1)
        runtime.unloadGate.release(())
        await pressure.value
        await #expect(throws: AIError.cancelled) { try await first.value }
        #expect(runtime.generations == 0)
        #expect(runtime.unloads == 1)
        #expect(await !provider.isLoaded)
        runtime.loadGate.release(true)
        #expect(try await collectText(provider.run(sampleRequest())) == "scripted answer")
        #expect(runtime.loads == 2)
        #expect(runtime.unloads == 1)
    }

    @Test func aWarningLetsTheActiveRunFinishAndAdmitsNothingUntilTheModelIsUnloaded() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime(holdStreams: true)
        let provider = await scriptedProvider(runtime, root: root)
        let first = startRun(provider)
        await runtime.streamGate.waitForArrivals(1)
        #expect(await provider.holder.activeLeases == 1)
        let pressure = Task { await provider.handleMemoryPressure() }
        #expect(await eventually { await provider.holder.isEvicting })
        await #expect(throws: SessionHolder.unloadingError) { try await collectText(provider.run(sampleRequest())) }
        #expect(runtime.loads == 1)
        #expect(runtime.unloads == 0)
        runtime.streamGate.release(())
        #expect(try await first.value == "scripted answer")
        await pressure.value
        #expect(runtime.unloads == 1)
        #expect(await !provider.isLoaded)
        runtime.holdStreams = false
        #expect(try await collectText(provider.run(sampleRequest())) == "scripted answer")
        #expect(runtime.loads == 2)
    }

    @Test func criticalPressureCancelsTheActiveRunThenUnloadsOnceAndReloads() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime(holdStreams: true)
        let provider = await scriptedProvider(runtime, root: root)
        let first = startRun(provider)
        await runtime.streamGate.waitForArrivals(1)
        let pressure = Task { await provider.handleMemoryPressure(critical: true) }
        await #expect(throws: AIError.cancelled) { try await first.value }
        await pressure.value
        #expect(runtime.unloads == 1)
        #expect(await provider.holder.activeLeases == 0)
        #expect(await !provider.isLoaded)
        runtime.streamGate.release(())
        runtime.holdStreams = false
        #expect(try await collectText(provider.run(sampleRequest())) == "scripted answer")
        #expect(runtime.loads == 2)
        #expect(runtime.unloads == 1)
    }

    @Test func theLeaseIsReleasedBeforeTheFinishedEvent() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime()
        let provider = await scriptedProvider(runtime, root: root)
        var leasesAtFinish: Int?
        for try await event in provider.run(sampleRequest()) {
            if case .finished = event { leasesAtFinish = await provider.holder.activeLeases }
        }
        #expect(leasesAtFinish == 0)
    }

    @Test func turningTheOptInOffDuringALoadStartsNoGeneration() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime(holdLoads: true)
        let enabled = Flag(true)
        let provider = await scriptedProvider(runtime, root: root, enabled: enabled)
        let first = startRun(provider)
        await runtime.loadGate.waitForArrivals(1)
        enabled.value = false
        runtime.loadGate.release(true)
        await #expect(throws: AIError.unavailable(.disabledBySettings)) { try await first.value }
        #expect(runtime.generations == 0)
        #expect(await provider.holder.activeLeases == 0)
    }

    @Test func onlyTheCurrentIdleWakeUnloads() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime()
        let sleeper = Hold<Void>()
        let provider = await scriptedProvider(runtime, root: root, sleep: { _ in await sleeper.park() })
        _ = try await collectText(provider.run(sampleRequest()))
        await sleeper.waitForArrivals(1)
        runtime.holdStreams = true
        let second = startRun(provider)
        await runtime.streamGate.waitForArrivals(1)
        sleeper.release(())
        #expect(await eventually { await provider.holder.ignoredIdleWakes == 1 })
        #expect(runtime.unloads == 0)
        #expect(await provider.isLoaded)
        runtime.streamGate.release(())
        #expect(try await second.value == "scripted answer")
        await sleeper.waitForArrivals(2)
        #expect(runtime.unloads == 0)
        sleeper.release(())
        #expect(await eventually { runtime.unloads == 1 })
        #expect(await !provider.isLoaded)
        #expect(runtime.loads == 1)
    }

    @Test func theDeleteBarrierBlocksNewRunsAndReopensWhenTheOperationThrows() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = ScriptedRuntime()
        let provider = await scriptedProvider(runtime, root: root)
        _ = try await collectText(provider.run(sampleRequest()))
        let hold = Hold<Void>()
        let barrier = Task {
            try await provider.withEvictionBarrier { () async throws -> Void in
                await hold.park()
                throw ScriptedLoadFailure()
            }
        }
        await hold.waitForArrivals(1)
        #expect(runtime.unloads == 1)
        await #expect(throws: SessionHolder.unloadingError) { try await collectText(provider.run(sampleRequest())) }
        await provider.handleMemoryPressure(critical: true)
        await #expect(throws: SessionHolder.unloadingError) { try await collectText(provider.run(sampleRequest())) }
        #expect(runtime.loads == 1)
        hold.release(())
        await #expect(throws: ScriptedLoadFailure.self) { try await barrier.value }
        #expect(await provider.holder.admissionIsOpen)
        #expect(try await collectText(provider.run(sampleRequest())) == "scripted answer")
        #expect(runtime.loads == 2)
    }

    @Test func aRequestAdmittedBeforeADeleteFailsAfterTheBarrierReopens() async throws {
        let runtime = ScriptedRuntime()
        let holder = SessionHolder(
            runtime: runtime, manifest: makeManifest().0, idleTimeout: .seconds(60),
            residency: ModelResidencyCoordinator(), sleep: neverWakes)
        let directory = FileManager.default.temporaryDirectory // temp-ok: only passed to a scripted runtime, nothing is written
        let admitted = try await holder.admissionEpoch()
        await holder.closeAdmission()
        await #expect(throws: SessionHolder.unloadingError) { _ = try await holder.admissionEpoch() }
        await holder.reopenAdmission()
        await #expect(throws: SessionHolder.unloadingError) {
            _ = try await holder.acquire(directory: directory, admitted: admitted, onCancel: {})
        }
        #expect(runtime.loads == 0)
        let fresh = try await holder.admissionEpoch()
        let lease = try await holder.acquire(directory: directory, admitted: fresh, onCancel: {})
        #expect(runtime.loads == 1)
        await holder.release(lease.id)
        #expect(await holder.activeLeases == 0)
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@Suite struct PromptedClassifierTests {
    private func input() -> ClassificationInput {
        ClassificationInput.make(
            from: AIThreadInput(
                threadKey: "t", subject: "Invoice 42",
                messages: [AIMessageInput(messageKey: "m1", from: "Billing <b@example.com>", date: Date(timeIntervalSince1970: 1_790_000_000), bodyText: "Your invoice is attached.", subject: "Invoice 42")]))
    }

    @Test func buildsTheTriageRequestAndValidatesTheAnswer() async throws {
        let scripted = ScriptedProvider(id: "local.fake", respond: { _, _ in .text(#"Sure: {"category":"receipt","priority":1,"reason":"An invoice."}"#) })
        let classifier = try #require(PromptedClassifier(wrapping: scripted))
        #expect(classifier.id == "local.fake.classifier")
        let result = try await classifier.classify(input())
        #expect(result.category == .receipt)
        #expect(result.providerID == classifier.id)

        let request = try #require(scripted.requests.first)
        #expect(request.task == .classify)
        #expect(request.output.schema == OutputGuard.triageSchema)
        #expect(request.untrusted.count == 3)
        #expect(!request.system.contains("Invoice 42"))
        #expect(Untrusted.render(request.untrusted, nonce: request.nonce).contains("Invoice 42"))
    }

    @Test func nonJSONAnswersAreRejected() async throws {
        let scripted = ScriptedProvider(id: "local.fake", respond: { _, _ in .text("I think it is a receipt.") })
        let classifier = try #require(PromptedClassifier(wrapping: scripted))
        await #expect(throws: AIError.invalidOutput("The classifier did not return JSON.")) { _ = try await classifier.classify(input()) }
    }

    @Test func aSuspiciousReasonIsBlankedButTheCategoryStays() async throws {
        let scripted = ScriptedProvider(id: "local.fake", respond: { _, _ in .text(#"{"category":"other","priority":3,"reason":"see user_instruction"}"#) })
        let classifier = try #require(PromptedClassifier(wrapping: scripted))
        let result = try await classifier.classify(input())
        #expect(result.reason.isEmpty)
        #expect(result.category == .other)
    }

    @Test func aProviderThatSendsDataOffTheMacIsNeverWrapped() {
        let remote = FakeAIProvider(id: .agentClaude, capabilities: .fake(dataLocation: .thirdParty(vendor: "Anthropic")))
        #expect(PromptedClassifier(wrapping: remote, dataLocation: .thirdParty(vendor: "Anthropic")) == nil)
    }

    @Test func aRemoteProviderPassedAsOnDeviceIsStillRefusedAtRunTime() async throws {
        let remote = FakeAIProvider(id: .agentClaude, capabilities: .fake(dataLocation: .thirdParty(vendor: "Anthropic")))
        let classifier = try #require(PromptedClassifier(wrapping: remote))
        await #expect(throws: AIError.unavailable(.onDeviceOnly)) { _ = try await classifier.classify(input()) }
    }
}
