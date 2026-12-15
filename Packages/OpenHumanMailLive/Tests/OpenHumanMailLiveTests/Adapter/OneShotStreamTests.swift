import Foundation
import Testing
@testable import OpenHumanMailLive

private struct ReadFailed: Error, Equatable {}

@Test(.timeLimit(.minutes(1))) func aOneShotStreamYieldsItsValueAndThenEnds() async throws {
    var values: [[String]] = []
    for try await value in MailStoreAdapter.once({ ["a", "b"] }) { values.append(value) }
    #expect(values == [["a", "b"]], "the loop ends after the one value instead of waiting forever")
}

@Test(.timeLimit(.minutes(1))) func aOneShotStreamPassesOnAReadError() async {
    await #expect(throws: ReadFailed.self) {
        var count = 0
        for try await _ in MailStoreAdapter.once({ () throws -> Int in throw ReadFailed() }) { count += 1 }
        #expect(count == 0)
    }
}
