import AppKit

// Decides who handles a scroll event over a message body. The conversation scroll view owns vertical scrolling;
// the message web view only scrolls sideways, and only when its page is wider than the pane. A trackpad gesture
// picks one target from its first movement and keeps it through its momentum, so a mostly vertical swipe never
// drifts sideways and a sideways pan never scrolls the conversation.
struct ReaderScrollRouter {
    enum Target: Equatable {
        case content
        case enclosing
    }

    enum Routing: Equatable {
        // The gesture has not moved yet: keep the event and send it with the first one that decides the target
        case hold
        case send(Target)
    }

    struct Event: Equatable {
        var phase: NSEvent.Phase
        var momentumPhase: NSEvent.Phase
        var deltaX: CGFloat
        var deltaY: CGFloat
    }

    static let holdLimit = 8

    private var lock: Target?
    private var held = 0
    // A touch that may become a gesture was sent to the conversation: whatever ends it goes the same way
    private var mayBeginPending = false

    mutating func route(_ event: Event, horizontallyScrollable: Bool) -> Routing {
        if event.phase.isEmpty, event.momentumPhase.isEmpty {
            // A mouse wheel (Shift + wheel arrives as a horizontal delta): each event decides on its own
            lock = nil
            held = 0
            mayBeginPending = false
            return .send(Self.target(event, horizontallyScrollable: horizontallyScrollable))
        }
        if !event.momentumPhase.isEmpty {
            let target = lock ?? .enclosing
            // The lock only has to last as long as its momentum, so a later touch never inherits it
            if !event.momentumPhase.isDisjoint(with: [.ended, .cancelled]) { lock = nil }
            return .send(target)
        }
        if event.phase.contains(.mayBegin) {
            // The previous lock may still be set (the momentum of an earlier swipe, or none at all), and its
            // momentum may still be arriving: leave it alone, and answer the cancellation of this touch here
            mayBeginPending = true
            return .send(.enclosing)
        }
        if mayBeginPending {
            mayBeginPending = false
            if event.phase.contains(.cancelled) { return .send(.enclosing) }
        }
        if event.phase.contains(.began) {
            lock = nil
            held = 0
        }
        if let lock { return .send(lock) }
        let ending = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        if !ending, event.deltaX == 0, event.deltaY == 0, held < Self.holdLimit {
            held += 1
            return .hold
        }
        held = 0
        let target = ending ? Target.enclosing : Self.target(event, horizontallyScrollable: horizontallyScrollable)
        lock = target
        return .send(target)
    }

    static func target(_ event: Event, horizontallyScrollable: Bool) -> Target {
        horizontallyScrollable && abs(event.deltaX) > abs(event.deltaY) ? .content : .enclosing
    }
}

extension ReaderScrollRouter.Event {
    init(_ event: NSEvent) {
        self.init(phase: event.phase, momentumPhase: event.momentumPhase,
                  deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY)
    }
}
