import AppKit
import Testing
@testable import MailUIMac

struct ReaderScrollRouterTests {
    typealias Event = ReaderScrollRouter.Event

    static func gesture(_ phase: NSEvent.Phase, _ dx: CGFloat, _ dy: CGFloat) -> Event {
        Event(phase: phase, momentumPhase: [], deltaX: dx, deltaY: dy)
    }

    static func momentum(_ phase: NSEvent.Phase, _ dx: CGFloat, _ dy: CGFloat) -> Event {
        Event(phase: [], momentumPhase: phase, deltaX: dx, deltaY: dy)
    }

    static func wheel(_ dx: CGFloat, _ dy: CGFloat) -> Event {
        Event(phase: [], momentumPhase: [], deltaX: dx, deltaY: dy)
    }

    static func routes(_ events: [Event], scrollable: Bool = true) -> [ReaderScrollRouter.Routing] {
        var router = ReaderScrollRouter()
        return events.map { router.route($0, horizontallyScrollable: scrollable) }
    }

    @Test func aSidewaysSwipeOverAWidePagePansItThroughItsMomentum() {
        let events = [
            Self.gesture(.began, -6, 1), Self.gesture(.changed, -12, 3), Self.gesture(.changed, 0, 9),
            Self.gesture(.ended, 0, 0), Self.momentum(.began, -20, 2), Self.momentum(.changed, -8, 6),
            Self.momentum(.ended, 0, 0),
        ]
        #expect(Self.routes(events) == Array(repeating: .send(.content), count: events.count))
    }

    @Test func aMostlyVerticalSwipeScrollsTheConversationAndNeverDriftsSideways() {
        let events = [
            Self.gesture(.began, 2, 9), Self.gesture(.changed, 14, 1), Self.gesture(.ended, 0, 0),
            Self.momentum(.began, 18, 4), Self.momentum(.ended, 0, 0),
        ]
        #expect(Self.routes(events) == Array(repeating: .send(.enclosing), count: events.count))
    }

    @Test func aPageThatFitsLeavesEverySwipeToTheConversation() {
        let events = [Self.gesture(.began, -9, 0), Self.gesture(.changed, -9, 0), Self.gesture(.ended, 0, 0),
                      Self.momentum(.began, -9, 0), Self.wheel(-9, 0)]
        #expect(Self.routes(events, scrollable: false) == Array(repeating: .send(.enclosing), count: events.count))
    }

    @Test func aGestureThatStartsStillIsDecidedByItsFirstMovement() {
        #expect(Self.routes([Self.gesture(.began, 0, 0), Self.gesture(.changed, 0, 0), Self.gesture(.changed, -5, 1)])
            == [.hold, .hold, .send(.content)])
        #expect(Self.routes([Self.gesture(.began, 0, 0), Self.gesture(.changed, 1, -5)]) == [.hold, .send(.enclosing)])
        #expect(Self.routes([Self.gesture(.began, 0, 0), Self.gesture(.ended, 0, 0)]) == [.hold, .send(.enclosing)])
    }

    @Test func aStillGestureIsHeldOnlyBriefly() {
        let still = [Self.gesture(.began, 0, 0)] + Array(repeating: Self.gesture(.stationary, 0, 0),
                                                         count: ReaderScrollRouter.holdLimit)
        let routes = Self.routes(still + [Self.gesture(.changed, -9, 0)])
        #expect(routes.prefix(ReaderScrollRouter.holdLimit) == ArraySlice(repeating: .hold, count: ReaderScrollRouter.holdLimit))
        #expect(routes.suffix(2) == [.send(.enclosing), .send(.enclosing)])
    }

    @Test func eachGestureChoosesAgain() {
        let events = [
            Self.gesture(.began, -8, 0), Self.gesture(.ended, 0, 0), Self.momentum(.began, -8, 0),
            Self.gesture(.mayBegin, 0, 0), Self.gesture(.began, 0, 7), Self.gesture(.changed, -9, 0),
            Self.gesture(.ended, 0, 0), Self.gesture(.began, -7, 2), Self.gesture(.changed, 0, 9),
        ]
        #expect(Self.routes(events) == [
            .send(.content), .send(.content), .send(.content), .send(.enclosing), .send(.enclosing), .send(.enclosing),
            .send(.enclosing), .send(.content), .send(.content),
        ])
    }

    @Test func aTouchThatNeverBeginsIsCancelledWhereItWasAnnounced() {
        // The previous swipe ended without its momentum clearing the lock, then a touch comes and goes
        let panned = [Self.gesture(.began, -8, 0), Self.gesture(.changed, -9, 0), Self.gesture(.ended, 0, 0)]
        #expect(Self.routes(panned + [Self.gesture(.mayBegin, 0, 0), Self.gesture(.cancelled, 0, 0)])
            == [.send(.content), .send(.content), .send(.content), .send(.enclosing), .send(.enclosing)])
        // After the momentum of a pan, a touch that is cancelled stays with the conversation too
        let coasted = panned + [Self.momentum(.began, -8, 0), Self.momentum(.ended, 0, 0)]
        #expect(Self.routes(coasted + [Self.gesture(.mayBegin, 0, 0), Self.gesture(.cancelled, 0, 0)]).suffix(2)
            == [.send(.enclosing), .send(.enclosing)])
        // A touch during momentum: the momentum keeps its target, the touch and its cancellation go together
        #expect(Self.routes(panned + [Self.momentum(.began, -8, 0), Self.gesture(.mayBegin, 0, 0),
                                      Self.momentum(.changed, -4, 0), Self.gesture(.cancelled, 0, 0),
                                      Self.momentum(.changed, -2, 0)]).suffix(4)
            == [.send(.enclosing), .send(.content), .send(.enclosing), .send(.content)])
        // The next gesture is decided fresh, and a later cancellation of a real gesture follows its lock
        #expect(Self.routes(coasted + [Self.gesture(.mayBegin, 0, 0), Self.gesture(.cancelled, 0, 0),
                                       Self.gesture(.mayBegin, 0, 0), Self.gesture(.began, -8, 0),
                                       Self.gesture(.cancelled, 0, 0)]).suffix(3)
            == [.send(.enclosing), .send(.content), .send(.content)])
    }

    @Test func aStaleLockDoesNotOutliveItsMomentum() {
        // Momentum arriving with no gesture before it has nothing to continue
        let events = [Self.gesture(.began, -8, 0), Self.momentum(.began, -8, 0), Self.momentum(.ended, 0, 0),
                      Self.momentum(.began, -8, 0)]
        #expect(Self.routes(events) == [.send(.content), .send(.content), .send(.content), .send(.enclosing)])
    }

    @Test func aMouseWheelDecidesEachStepOnItsOwn() {
        // Shift + wheel reaches the app as a horizontal delta
        #expect(Self.routes([Self.wheel(-3, 0), Self.wheel(0, -3), Self.wheel(-3, 1), Self.wheel(1, 1)])
            == [.send(.content), .send(.enclosing), .send(.content), .send(.enclosing)])
        #expect(Self.routes([Self.gesture(.began, -8, 0), Self.wheel(0, 4), Self.momentum(.changed, -8, 0)])
            == [.send(.content), .send(.enclosing), .send(.enclosing)])
    }

    @MainActor @Test func overflowMessagesAreValidated() {
        #expect(OverflowMessageRouter.parse(NSNumber(value: 1)) == true)
        #expect(OverflowMessageRouter.parse(NSNumber(value: 0)) == false)
        #expect(OverflowMessageRouter.parse(NSNumber(value: 2)) == nil)
        #expect(OverflowMessageRouter.parse(NSNumber(value: Double.nan)) == nil)
        #expect(OverflowMessageRouter.parse("1") == nil)
        #expect(OverflowMessageRouter.parse([NSNumber(value: 1)]) == nil)
    }
}
