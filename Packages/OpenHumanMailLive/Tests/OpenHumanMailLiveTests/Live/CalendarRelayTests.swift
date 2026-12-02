import Foundation
import OpenHumanGmail
import Synchronization
import Testing
@testable import OpenHumanMailLive

@Suite struct CalendarRelayTests {
    static let sends = 20_000

    @Test func fetchRelayStaysCallableAfterManySendsOnASmallStack() async {
        let relay = FetchRelay()
        let count = Mutex(0)
        relay.set { _ in count.withLock { $0 += 1 } }
        let record = CalendarFetchRecord(kind: .events, from: Date(timeIntervalSince1970: 0),
                                         to: Date(timeIntervalSince1970: 86_400), duration: .zero,
                                         count: 0, failure: nil)

        await Self.onSmallStack {
            for _ in 0..<Self.sends { relay.send(record) }
        }

        #expect(count.withLock { $0 } == Self.sends)
    }

    @Test func tokenEventRelayStaysCallableAfterManySendsOnASmallStack() async {
        let relay = TokenEventRelay()
        let count = Mutex(0)
        relay.set { _ in count.withLock { $0 += 1 } }
        let event = TokenEvent.signedOut(account: "robin@example.com")

        await Self.onSmallStack {
            for _ in 0..<Self.sends { relay.send(event) }
        }

        #expect(count.withLock { $0 } == Self.sends)
    }

    static func onSmallStack(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let thread = Thread {
                body()
                done.resume()
            }
            thread.stackSize = 256 * 1024
            thread.start()
        }
    }
}
