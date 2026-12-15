import Foundation
import Testing

@testable import OpenHumanAI
@testable import OpenHumanAIMLX
@testable import OpenHumanAIModelStore

@Suite struct ModelResidencyCoordinatorTests {
    @Test func defaultLimitCapsConstrainedMacsToOneAndAllowsTwoOnHighMemoryMacs() {
        let gib: UInt64 = 1_073_741_824
        #expect(ModelResidencyCoordinator.defaultMaxWarmModels(physicalMemoryBytes: 8 * gib) == 1)
        #expect(ModelResidencyCoordinator.defaultMaxWarmModels(physicalMemoryBytes: 16 * gib) == 1)
        #expect(ModelResidencyCoordinator.defaultMaxWarmModels(physicalMemoryBytes: 24 * gib) == 1)
        #expect(ModelResidencyCoordinator.defaultMaxWarmModels(physicalMemoryBytes: 32 * gib) == 1)
        #expect(ModelResidencyCoordinator.defaultMaxWarmModels(physicalMemoryBytes: 36 * gib) == 1)
        #expect(ModelResidencyCoordinator.defaultMaxWarmModels(physicalMemoryBytes: 48 * gib) == 2)
        #expect(ModelResidencyCoordinator.defaultMaxWarmModels(physicalMemoryBytes: 64 * gib) == 2)
        #expect(ModelResidencyCoordinator(maxWarmModels: 0).maxWarmModels == 1)
    }

    @Test func loadingASecondModelEvictsAnIdleSiblingBeforeStartingTheNewLoad() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ModelResidencyCoordinator(maxWarmModels: 1)
        let runtimeA = ScriptedRuntime(holdUnloads: true)
        let runtimeB = ScriptedRuntime()
        let providerA = await scriptedProvider(runtimeA, root: root.appendingPathComponent("a"), id: "model-a", residency: coordinator)
        let providerB = await scriptedProvider(runtimeB, root: root.appendingPathComponent("b"), id: "model-b", residency: coordinator)

        #expect(try await collectText(providerA.run(sampleRequest())) == "scripted answer")
        #expect(runtimeA.loads == 1)
        #expect(await providerA.isLoaded)
        #expect(coordinator.warmModelIDs == ["model-a"])

        let runB = startRun(providerB)
        await runtimeA.unloadGate.waitForArrivals(1)
        #expect(runtimeB.loads == 0, "the idle sibling finishes unloading before the new model starts loading")

        runtimeA.unloadGate.release(())
        #expect(try await runB.value == "scripted answer")
        #expect(runtimeA.unloads == 1)
        #expect(await !providerA.isLoaded)
        #expect(runtimeB.loads == 1)
        #expect(runtimeB.unloads == 0)
        #expect(await providerB.isLoaded)
        #expect(coordinator.warmModelCount == 1)
        #expect(coordinator.warmModelIDs == ["model-b"])
    }

    @Test func anActiveSessionIsNotEvictedMidInferenceAndEvictsOnceIdle() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ModelResidencyCoordinator(maxWarmModels: 1)
        let runtimeA = ScriptedRuntime(holdStreams: true)
        let runtimeB = ScriptedRuntime(holdStreams: true)
        let providerA = await scriptedProvider(runtimeA, root: root.appendingPathComponent("a"), id: "model-a", residency: coordinator)
        let providerB = await scriptedProvider(runtimeB, root: root.appendingPathComponent("b"), id: "model-b", residency: coordinator)

        let runA = startRun(providerA)
        await runtimeA.streamGate.waitForArrivals(1)
        #expect(await providerA.holder.activeLeases == 1)

        let runB = startRun(providerB)
        await runtimeB.streamGate.waitForArrivals(1)
        #expect(runtimeA.unloads == 0, "active inference is never evicted mid-stream")
        #expect(await providerA.isLoaded)
        #expect(await providerB.isLoaded)
        #expect(coordinator.warmModelCount == 2)

        runtimeA.streamGate.release(())
        #expect(try await runA.value == "scripted answer")
        await coordinator.waitForPendingEvictions()
        #expect(runtimeA.unloads == 1, "once idle while over cap, the finished sibling unloads cleanly")
        #expect(await !providerA.isLoaded)
        #expect(runtimeB.unloads == 0)
        #expect(await providerB.isLoaded)

        runtimeB.streamGate.release(())
        #expect(try await runB.value == "scripted answer")
        await coordinator.waitForPendingEvictions()
        #expect(runtimeB.unloads == 0)
        #expect(await providerB.isLoaded)
        #expect(coordinator.warmModelCount == 1)
        #expect(coordinator.warmModelIDs == ["model-b"])
    }

    @Test func anIdleSecondProviderTrimsWhileTheFirstRemainsActive() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ModelResidencyCoordinator(maxWarmModels: 1)
        let runtimeA = ScriptedRuntime(holdStreams: true)
        let runtimeB = ScriptedRuntime()
        let providerA = await scriptedProvider(runtimeA, root: root.appendingPathComponent("a"), id: "model-a", residency: coordinator)
        let providerB = await scriptedProvider(runtimeB, root: root.appendingPathComponent("b"), id: "model-b", residency: coordinator)

        let runA = startRun(providerA)
        await runtimeA.streamGate.waitForArrivals(1)

        #expect(try await collectText(providerB.run(sampleRequest())) == "scripted answer")
        await coordinator.waitForPendingEvictions()
        #expect(runtimeA.unloads == 0)
        #expect(await providerA.isLoaded)
        #expect(runtimeB.unloads == 1)
        #expect(await !providerB.isLoaded)
        #expect(coordinator.warmModelIDs == ["model-a"])

        runtimeA.streamGate.release(())
        #expect(try await runA.value == "scripted answer")
        await coordinator.waitForPendingEvictions()
        #expect(runtimeA.unloads == 0)
        #expect(await providerA.isLoaded)
    }

    @Test func reusingTheSameProviderDoesNotEvictOrReload() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ModelResidencyCoordinator(maxWarmModels: 1)
        let runtime = ScriptedRuntime()
        let provider = await scriptedProvider(runtime, root: root, id: "model-a", residency: coordinator)

        for _ in 0..<3 {
            #expect(try await collectText(provider.run(sampleRequest())) == "scripted answer")
        }
        await coordinator.waitForPendingEvictions()
        #expect(runtime.loads == 1)
        #expect(runtime.unloads == 0)
        #expect(await provider.isLoaded)
        #expect(coordinator.warmModelCount == 1)
        #expect(coordinator.warmModelIDs == ["model-a"])
    }

    @Test func capOfTwoEvictsTheLeastRecentlyUsedIdleSibling() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ModelResidencyCoordinator(maxWarmModels: 2)
        let runtimeA = ScriptedRuntime()
        let runtimeB = ScriptedRuntime()
        let runtimeC = ScriptedRuntime()
        let providerA = await scriptedProvider(runtimeA, root: root.appendingPathComponent("a"), id: "model-a", residency: coordinator)
        let providerB = await scriptedProvider(runtimeB, root: root.appendingPathComponent("b"), id: "model-b", residency: coordinator)
        let providerC = await scriptedProvider(runtimeC, root: root.appendingPathComponent("c"), id: "model-c", residency: coordinator)

        _ = try await collectText(providerA.run(sampleRequest()))
        _ = try await collectText(providerB.run(sampleRequest()))
        #expect(coordinator.warmModelIDs == ["model-a", "model-b"])
        #expect(runtimeA.unloads == 0 && runtimeB.unloads == 0)

        // Touch model-a so model-b becomes the least-recently-used warm sibling.
        _ = try await collectText(providerA.run(sampleRequest()))
        #expect(runtimeA.loads == 1)
        #expect(coordinator.warmModelIDs == ["model-b", "model-a"])

        _ = try await collectText(providerC.run(sampleRequest()))
        #expect(runtimeB.unloads == 1)
        #expect(await !providerB.isLoaded)
        #expect(runtimeA.unloads == 0)
        #expect(await providerA.isLoaded)
        #expect(await providerC.isLoaded)
        #expect(coordinator.warmModelCount == 2)
        #expect(coordinator.warmModelIDs == ["model-a", "model-c"])
    }

    @Test func residencyEvictionRespectsTheDeleteBarrier() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ModelResidencyCoordinator(maxWarmModels: 1)
        let runtimeA = ScriptedRuntime()
        let runtimeB = ScriptedRuntime()
        let providerA = await scriptedProvider(runtimeA, root: root.appendingPathComponent("a"), id: "model-a", residency: coordinator)
        let providerB = await scriptedProvider(runtimeB, root: root.appendingPathComponent("b"), id: "model-b", residency: coordinator)

        _ = try await collectText(providerA.run(sampleRequest()))
        let barrierHold = Hold<Void>()
        let barrier = Task {
            try await providerA.withEvictionBarrier { () async throws -> Void in
                await barrierHold.park()
            }
        }
        await barrierHold.waitForArrivals(1)
        #expect(runtimeA.unloads == 1)

        #expect(try await collectText(providerB.run(sampleRequest())) == "scripted answer")
        #expect(runtimeB.loads == 1)
        await #expect(throws: SessionHolder.unloadingError) { try await collectText(providerA.run(sampleRequest())) }

        barrierHold.release(())
        try await barrier.value
        #expect(await providerA.holder.admissionIsOpen)
        #expect(coordinator.warmModelIDs == ["model-b"])
    }

    @Test func coordinatorPropagatesMemoryPressureToAllRegisteredProviders() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ModelResidencyCoordinator(maxWarmModels: 2)
        let runtimeA = ScriptedRuntime(holdUnloads: true)
        let runtimeB = ScriptedRuntime(holdStreams: true)
        let providerA = await scriptedProvider(runtimeA, root: root.appendingPathComponent("a"), id: "model-a", residency: coordinator)
        let providerB = await scriptedProvider(runtimeB, root: root.appendingPathComponent("b"), id: "model-b", residency: coordinator)

        _ = try await collectText(providerA.run(sampleRequest()))
        let activeB = startRun(providerB)
        await runtimeB.streamGate.waitForArrivals(1)

        let warning = Task { await coordinator.handleMemoryPressure(critical: false) }
        await runtimeA.unloadGate.waitForArrivals(1)
        #expect(runtimeB.unloads == 0, "warning lets the active run finish")
        runtimeA.unloadGate.release(())
        runtimeB.streamGate.release(())
        #expect(try await activeB.value == "scripted answer")
        await warning.value
        #expect(runtimeA.unloads == 1)
        #expect(runtimeB.unloads == 1)
        #expect(coordinator.warmModelCount == 0)

        let runtimeC = ScriptedRuntime()
        let runtimeD = ScriptedRuntime(holdStreams: true)
        let providerC = await scriptedProvider(runtimeC, root: root.appendingPathComponent("c"), id: "model-c", residency: coordinator)
        let providerD = await scriptedProvider(runtimeD, root: root.appendingPathComponent("d"), id: "model-d", residency: coordinator)
        _ = try await collectText(providerC.run(sampleRequest()))
        let activeD = startRun(providerD)
        await runtimeD.streamGate.waitForArrivals(1)

        await coordinator.handleMemoryPressure(critical: true)
        await #expect(throws: AIError.cancelled) { try await activeD.value }
        runtimeD.streamGate.release(())
        #expect(runtimeC.unloads == 1)
        #expect(runtimeD.unloads == 1)
        #expect(coordinator.warmModelCount == 0)
    }

    @Test func droppedProvidersUnregisterCleanly() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ModelResidencyCoordinator(maxWarmModels: 1)
        func runEphemeral() async throws {
            let provider = await scriptedProvider(ScriptedRuntime(), root: root, id: "ephemeral", residency: coordinator)
            #expect(coordinator.registeredCount == 1)
            _ = try await collectText(provider.run(sampleRequest()))
            #expect(coordinator.warmModelCount == 1)
        }
        try await runEphemeral()
        #expect(await eventually { coordinator.registeredCount == 0 && coordinator.warmModelCount == 0 }) // flake-ok: waits for the finished stream producer task to release provider
        #expect(coordinator.registeredCount == 0)
        #expect(coordinator.warmModelCount == 0)
    }
}
