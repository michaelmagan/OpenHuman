/// An immutable reference to a `Sendable` value, most often a closure.
///
/// Keep closures in a `Mutex` as `Mutex<SendableBox<F>?>` rather than `Mutex<F?>`. With a function type
/// stored directly, each `withLock` call reabstracts the closure and writes a re-wrapped copy back, so the
/// stored closure grows on every access until calling it overflows the stack. Boxed, a read copies a reference.
public final class SendableBox<Value: Sendable>: Sendable {
    public let value: Value

    public init(_ value: Value) {
        self.value = value
    }
}
