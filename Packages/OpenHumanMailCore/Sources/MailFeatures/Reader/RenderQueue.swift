import Foundation
import MailModel
import MailRender
import Synchronization

public actor RenderQueue {
    private struct CacheKey: Hashable {
        let key: RenderCacheKey
        let contentHash: Int
    }

    public nonisolated let settings: (any SettingsPort)?
    private nonisolated let current: Mutex<MessageRenderer>
    private var cache: BoundedLRU<CacheKey, RenderedBody>
    public private(set) var renderCount = 0
    public private(set) var skippedCancelled = 0
    /// Every call to `render` or `renderUnlessCancelled`, whether it hits the cache, renders or is skipped.
    public private(set) var requestCount = 0
    public var cachedBytes: Int { cache.totalCost }
    public var cachedCount: Int { cache.count }

    public static let defaultByteLimit = 64 * 1_048_576

    public init(renderer: MessageRenderer = MessageRenderer(), capacity: Int = 200,
                byteLimit: Int = RenderQueue.defaultByteLimit, settings: (any SettingsPort)? = nil) {
        current = Mutex(renderer)
        cache = BoundedLRU(countLimit: capacity, costLimit: byteLimit)
        self.settings = settings
    }

    public nonisolated var renderer: MessageRenderer { current.withLock { $0 } }

    public nonisolated func setRenderer(_ renderer: MessageRenderer) {
        current.withLock { $0 = renderer }
    }

    public func render(_ content: MessageContent, for key: MessageKey, context: RenderContext = RenderContext(),
                       renderer: MessageRenderer? = nil) -> RenderedBody {
        requestCount += 1
        let renderer = renderer ?? self.renderer
        let cacheKey = Self.cacheKey(content, for: key, context: context, renderer: renderer)
        if let hit = cache.value(for: cacheKey) { return hit }
        return produce(content, for: key, cacheKey: cacheKey, context: context, renderer: renderer)
    }

    public func renderUnlessCancelled(_ content: MessageContent, for key: MessageKey, context: RenderContext = RenderContext(),
                                      renderer: MessageRenderer? = nil) -> RenderedBody? {
        requestCount += 1
        let renderer = renderer ?? self.renderer
        let cacheKey = Self.cacheKey(content, for: key, context: context, renderer: renderer)
        if let hit = cache.value(for: cacheKey) { return hit }
        if Task.isCancelled {
            skippedCancelled += 1
            return nil
        }
        return produce(content, for: key, cacheKey: cacheKey, context: context, renderer: renderer)
    }

    public func isCached(_ content: MessageContent, for key: MessageKey, context: RenderContext,
                         renderer: MessageRenderer) -> Bool {
        cache.contains(Self.cacheKey(content, for: key, context: context, renderer: renderer))
    }

    private func produce(_ content: MessageContent, for key: MessageKey, cacheKey: CacheKey, context: RenderContext,
                         renderer: MessageRenderer) -> RenderedBody {
        let rendered = renderer.render(content, for: key, context: context)
        renderCount += 1
        cache.insert(rendered, for: cacheKey, cost: rendered.approximateBytes)
        return rendered
    }

    private static func cacheKey(_ content: MessageContent, for key: MessageKey, context: RenderContext,
                                 renderer: MessageRenderer) -> CacheKey {
        CacheKey(key: renderer.cacheKey(for: key, context: context), contentHash: contentHash(content))
    }

    private static func contentHash(_ content: MessageContent) -> Int {
        var hasher = Hasher()
        hasher.combine(content.html)
        hasher.combine(content.text)
        return hasher.finalize()
    }
}
