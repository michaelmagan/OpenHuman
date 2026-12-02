import Foundation
import Synchronization
import Testing
@testable import OpenHumanCore

@Suite(.serialized) struct LogMirrorTests {
    @Test func mirrorReceivesRedactedLinesUntilRemoved() {
        let seen = Mutex<[Log.Record]>([])
        let marker = "mirror-\(UUID().uuidString)"
        Log.setMirror { record in
            guard record.message.contains(marker) else { return }
            seen.withLock { $0.append(record) }
        }
        Log(.sync).error("\(marker) token ya29.a0AfH6SMBx-y_z refresh=1//0gAbC end")
        Log.setMirror(nil)
        Log(.sync).error("\(marker) after removal")

        let records = seen.withLock { $0 }
        #expect(records.count == 1)
        #expect(records.first?.category == .sync)
        #expect(records.first?.level == "error")
        #expect(records.first?.message == "\(marker) token <redacted> refresh=<redacted> end")
    }

    @Test func mirrorStaysCallableAfterManyLinesOnASmallStack() async {
        let count = Mutex(0)
        let marker = "flat-\(UUID().uuidString)"
        Log.setMirror { record in
            guard record.message == marker else { return }
            count.withLock { $0 += 1 }
        }
        defer { Log.setMirror(nil) }

        await SmallStack.run {
            let log = Log(.sync)
            for _ in 0..<20_000 { log.debug(marker) }
        }

        #expect(count.withLock { $0 } == 20_000)
    }
}

enum SmallStack {
    /// Runs `body` on a thread with a 256 KB stack, so unbounded closure nesting overflows quickly.
    static func run(_ body: @escaping @Sendable () -> Void) async {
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
