import Foundation
import Observation
import Synchronization

/// One zoom level for the whole app, like a browser's: the theme's type, spacing and component sizes, the window
/// chrome metrics, the reader's page zoom and the composer's text all follow it.
///
/// The level is kept on this Mac only. It is read from any thread (the chrome metrics are plain values), and reading
/// it inside a SwiftUI body or an observation loop tracks it like any `@Observable` property.
public final class AppZoom: Observable, Sendable {
    public static let steps: [Double] = [0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0]
    public static let key = "dev.openhuman.mail.appZoom"
    /// The reader text zoom of earlier builds, which scaled the conversation list and the reader only. It becomes the
    /// app zoom the first time this build runs.
    public static let earlierReaderKey = "dev.openhuman.mail.reader.textZoom"

    #if os(macOS)
    public static let shared = AppZoom(defaults: .standard)
    #else
    // Why: iOS follows Dynamic Type and has no zoom commands, so a level saved by an earlier build never applies there
    public static let shared = AppZoom(defaults: nil)
    #endif

    // Why: UserDefaults is not marked Sendable, but Foundation documents it as thread-safe, and this reference is
    // immutable and only used for get and set calls; the level itself lives in the Mutex
    nonisolated(unsafe) private let defaults: UserDefaults?
    private let registrar = ObservationRegistrar()
    private let storage: Mutex<Double>

    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        storage = Mutex(Self.stored(in: defaults))
    }

    static func stored(in defaults: UserDefaults?) -> Double {
        guard let defaults else { return 1 }
        if defaults.object(forKey: key) != nil {
            let value = defaults.double(forKey: key)
            return steps.contains(value) ? value : 1
        }
        let earlier = defaults.double(forKey: earlierReaderKey)
        return steps.contains(earlier) ? earlier : 1
    }

    /// The zoom level: 1 is actual size.
    public var factor: Double {
        registrar.access(self, keyPath: \.factor)
        return storage.withLock { $0 }
    }

    public var canZoomIn: Bool { factor < Self.steps[Self.steps.count - 1] }
    public var canZoomOut: Bool { factor > Self.steps[0] }
    public var isActualSize: Bool { factor == 1 }
    public var percentText: String { Self.percent(factor) }

    public static func percent(_ zoom: Double) -> String { "\(Int((zoom * 100).rounded()))%" }

    public func zoomIn() {
        let current = factor
        set(Self.steps.first { $0 > current } ?? current)
    }

    public func zoomOut() {
        let current = factor
        set(Self.steps.last { $0 < current } ?? current)
    }

    public func reset() { set(1) }

    /// Sets a level from `steps`; any other value is ignored.
    public func set(_ value: Double) { set(value, saving: true) }

    /// Renders and tests change the shared level without saving it, so a run never leaves the app zoomed.
    public func set(_ value: Double, saving: Bool) {
        guard Self.steps.contains(value), value != storage.withLock({ $0 }) else { return }
        registrar.withMutation(of: self, keyPath: \.factor) {
            storage.withLock { $0 = value }
        }
        if saving { defaults?.set(value, forKey: Self.key) }
    }

    /// A length at this zoom, to the nearest half point.
    public func scale(_ value: Double) -> Double {
        let zoom = factor
        guard zoom != 1 else { return value }
        return (value * zoom * 2).rounded() / 2
    }

    /// A length at the shared zoom, for the fixed chrome metrics.
    public static func scaled(_ value: CGFloat) -> CGFloat { CGFloat(shared.scale(Double(value))) }
}
