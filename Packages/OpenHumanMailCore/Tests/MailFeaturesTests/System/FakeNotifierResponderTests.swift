import MailFakes
import MailModel
import Synchronization
import Testing

@MainActor
@Suite struct FakeNotifierResponderTests {
    @Test func responderStaysCallableAfterManyResponses() {
        let notifier = FakeSystemNotifier(authorization: .authorized)
        let count = Mutex(0)
        notifier.setResponder { _ in count.withLock { $0 += 1 } }
        let response = NotificationResponse(identifier: "n1", action: .open)

        for _ in 0..<20_000 { notifier.respond(response) }

        #expect(count.withLock { $0 } == 20_000)
    }
}
