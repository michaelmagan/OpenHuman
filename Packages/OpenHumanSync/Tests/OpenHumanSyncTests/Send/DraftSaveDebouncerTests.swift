import Foundation
import OpenHumanCore
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct DraftSaveDebouncerTests {
    private func uploads(_ h: WriteHarness, _ id: DraftID) throws -> [OperationItem] {
        try h.ops().filter { if case .upsertDraft(id, _) = $0.payload { return true } else { return false } }
    }

    private func edit(_ h: WriteHarness, _ id: DraftID, _ text: String) throws {
        _ = try h.store.updateDraft(id, content: MarkerAndScheduleTests.content(text), expectedVersion: nil)
    }

    @Test func steadyTypingUploadsOnceAfterThePauseNotEveryFiveSeconds() async throws {
        let clock = TestClock(now: Date())
        let h = try await WriteHarness(clock: clock)
        let enqueued = EventCounter()
        let debouncer = DraftSaveDebouncer(store: h.store, clock: clock) { _, _ in enqueued.bump() }
        let id = try h.newDraft()
        for n in 0..<20 {
            if n > 0 { clock.advance(by: .seconds(1)) }
            try edit(h, id, "Typing \(n)")
            await debouncer.noteEdit(id)
        }
        #expect(enqueued.count == 0, "every edit moved the upload past the next one")
        clock.advance(by: .seconds(4))
        #expect(enqueued.count == 0)
        clock.advance(by: .seconds(1))
        try await eventually("one upload after the pause") { enqueued.count == 1 }
        #expect(try uploads(h, id).count == 1)
        #expect(await debouncer.pending.isEmpty)
        clock.advance(by: .seconds(60))
        #expect(enqueued.count == 1)
    }

    @Test func aLongSessionStillUploadsAtTheMaximumWait() async throws {
        let clock = TestClock(now: Date())
        let h = try await WriteHarness(clock: clock)
        let enqueued = EventCounter()
        let debouncer = DraftSaveDebouncer(store: h.store, clock: clock) { _, _ in enqueued.bump() }
        let id = try h.newDraft()
        for n in 0..<30 {
            if n > 0 { clock.advance(by: .seconds(1)) }
            try edit(h, id, "Typing \(n)")
            await debouncer.noteEdit(id)
        }
        #expect(enqueued.count == 0)
        clock.advance(by: .seconds(1))
        try await eventually("the maximum wait uploads during typing") { enqueued.count == 1 }
        #expect(await debouncer.pending.isEmpty)

        try edit(h, id, "Typing on")
        await debouncer.noteEdit(id)
        #expect(await debouncer.pending == [id], "the next edit starts a new wait")
        clock.advance(by: .seconds(5))
        try await eventually("the next pause uploads again") { enqueued.count == 2 }
    }

    @Test func aDraftWithLargeAttachmentsWaitsLonger() async throws {
        let clock = TestClock(now: Date())
        let h = try await WriteHarness(clock: clock)
        let enqueued = EventCounter()
        let debouncer = DraftSaveDebouncer(store: h.store, clock: clock) { _, _ in enqueued.bump() }
        let attachment = DraftAttachment(localPath: "synthetic-large.pdf", filename: "synthetic-large.pdf",
                                         mimeType: "application/pdf", size: 10 * 1024 * 1024, isInline: false)
        let id = try h.newDraft(attachments: [attachment])
        var content = MarkerAndScheduleTests.content("Typing with a large file")
        content.attachments = [attachment]
        _ = try h.store.updateDraft(id, content: content, expectedVersion: nil)
        await debouncer.noteEdit(id)
        clock.advance(by: .seconds(5))
        #expect(enqueued.count == 0, "a large draft waits for a longer pause")
        clock.advance(by: .seconds(10))
        try await eventually("uploaded after the longer pause") { enqueued.count == 1 }
    }

    @Test func aDraftWithNoChangeSinceItsLastUploadIsNotUploadedAgain() async throws {
        let clock = TestClock(now: Date())
        let h = try await WriteHarness(clock: sendClock())
        let enqueued = EventCounter()
        let debouncer = DraftSaveDebouncer(store: h.store, clock: clock) { _, _ in enqueued.bump() }
        let id = try h.newDraft()
        try edit(h, id, "Typed")
        await debouncer.noteEdit(id)
        #expect(try await h.upload(id, drainer: h.drainer(api: try h.client)).isDirty == false)

        clock.advance(by: .seconds(5))
        try await eventually("timer settled") { await debouncer.pending.isEmpty }
        #expect(enqueued.count == 0, "the version already on Gmail is not uploaded again")
        #expect(await debouncer.flush(id) == nil)
        #expect(try uploads(h, id).count == 1)
    }
}
