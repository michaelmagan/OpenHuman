import Foundation
import OpenHumanAI
import OpenHumanAIModelStore

public final class LocalClassifierService: Sendable {
    public let manifest: ModelManifest
    public let rootDirectory: URL
    public let store: ModelStore
    public let provider: LocalModelProvider
    public let classifier: PromptedClassifier
    public let gate: LocalClassifierGate

    public enum State: Sendable, Hashable {
        case notDownloaded(partialBytes: Int64)
        case downloading(DownloadProgress)
        case verifying
        case ready
        case failed(String)
    }

    public struct Leftover: Sendable, Hashable {
        public let manifest: ModelManifest
        public let bytesOnDisk: Int64
    }

    public init(manifest: ModelManifest = LocalClassifierModels.offered, rootDirectory: URL = ModelStore.defaultRoot,
                runtime: any LocalModelRuntime, transport: any DownloadTransport = URLSessionDownloadTransport(),
                freeSpace: @escaping @Sendable (URL) throws -> Int64 = ModelStore.systemFreeSpace,
                allowsLoading: @escaping @Sendable () -> Bool, gate: LocalClassifierGate,
                residency: ModelResidencyCoordinator = .shared) {
        self.manifest = manifest
        self.rootDirectory = rootDirectory
        self.gate = gate
        self.store = ModelStore(rootDirectory: rootDirectory, transport: transport, freeSpace: freeSpace)
        self.provider = LocalModelProvider(manifest: manifest, store: store, runtime: runtime,
                                           allowsModelLoading: allowsLoading, residency: residency)
        self.classifier = PromptedClassifier(
            wrapping: provider, id: AIProviderID(LocalClassifierModels.classifierID(for: manifest)),
            displayName: manifest.displayName, gate: gate)!
    }

    public var sizeBytes: Int64 { manifest.totalBytes }

    public func leftovers(of retired: [ModelManifest] = LocalClassifierModels.retired) async -> [Leftover] {
        var found: [Leftover] = []
        for old in retired where old.id != manifest.id {
            let stored = old.totalBytes - (await store.remainingBytes(for: old))
            if stored > 0 { found.append(Leftover(manifest: old, bytesOnDisk: stored)) }
        }
        return found
    }

    public func deleteLeftover(_ old: ModelManifest) async throws {
        guard old.id != manifest.id else { return }
        try await store.delete(old)
    }

    public func state() async -> State {
        Self.state(await store.state(for: manifest), partial: await partialBytes())
    }

    public func partialBytes() async -> Int64 {
        guard await store.installedDirectory(for: manifest) == nil else { return 0 }
        return manifest.totalBytes - (await store.remainingBytes(for: manifest))
    }

    public func download(confirmedSizeBytes: Int64) async -> AsyncStream<DownloadState> {
        await store.download(manifest, confirmedSizeBytes: confirmedSizeBytes)
    }

    public func cancel() async { await store.cancel(manifest) }

    public func delete() async throws {
        try await provider.withEvictionBarrier { try await self.store.delete(self.manifest) }
    }

    public func updates() async -> AsyncStream<DownloadState> { await store.updates(for: manifest) }

    public static func state(_ download: DownloadState, partial: Int64) -> State {
        switch download {
        case .idle, .cancelled: return .notDownloaded(partialBytes: max(0, partial))
        case .downloading(let progress): return .downloading(progress)
        case .verifying: return .verifying
        case .ready: return .ready
        case .failed(let error): return .failed(failureText(error))
        }
    }

    public static func failureText(_ error: ModelStoreError) -> String {
        switch error {
        case .checksumMismatch, .sizeMismatch:
            return "The download was damaged and was removed. Try again."
        case .insufficientDiskSpace:
            return "Not enough free space for the model. Free some space or choose another folder."
        case .sizeNotConfirmed:
            return "The download needs your confirmation."
        case .tooLarge:
            return "The model is larger than expected and was not downloaded."
        case .transport:
            return "The download stopped. Try again to resume it."
        case .alreadyDownloading:
            return "The model is already downloading."
        case .invalidManifest, .notInstalled:
            return "This model can't be downloaded."
        }
    }
}
