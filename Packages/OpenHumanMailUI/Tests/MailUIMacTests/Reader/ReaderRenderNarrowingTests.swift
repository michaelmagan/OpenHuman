import AppKit
import MailFakes
import MailFeatures
import MailModel
import MailRender
import MailTheme
import OpenHumanCore
import Testing
@testable import MailUIMac

@MainActor
@Suite(.serialized)
struct ReaderRenderNarrowingTests {
    typealias F = UIFixtures

    @Test func theHeaderAccessoryButtonSurvivesRenders() async throws {
        let accessory = UIRecordingAccessory()
        let detail = F.conversation(5, count: 2)
        var bodies: [MessageKey: MessageContent] = [:]
        for m in detail.messages { bodies[m.id] = MessageContent(html: nil, text: "Plain body of \(m.id.rowID)") }
        let h = try await ReaderHarness.make(UITestSource(details: [detail], bodies: bodies), thread: detail.id,
                                             accessorySlot: ReaderHeaderAccessoryStore(current: accessory))
        defer { h.close() }
        let key = try #require(detail.messages.last?.id)
        try await until { h.container(key)?.header?.accessoryTitle == "· Unsubscribe" }
        let header = try await h.header(key)
        let button = try #require(header.accessoryButton)
        let identity = ObjectIdentifier(button)

        let triggers: [@MainActor () -> Void] = [
            { h.model.toggleQuotedText(key) },
            { #expect(h.model.focusPrevious() || h.model.focusNext()) },
            { h.model.toggleQuotedText(key) },
        ]
        for trigger in triggers {
            let before = h.controller.renderCount
            trigger()
            try await until { h.controller.renderCount > before }
            let current = try #require(h.container(key)?.header)
            #expect(current === header)
            #expect(current.accessoryButton.map(ObjectIdentifier.init) == identity)
            #expect(current.accessoryTitle == "· Unsubscribe")
        }
        #expect(button.superview != nil, "the kept button stays in the header")
    }

    @Test func otherRowsChangingDoesNotRenderTheReader() async throws {
        let (h, newest) = try await openListedThread()
        defer { h.close() }
        let list = try #require(h.router.active?.list)
        let other = F.thread(2)
        try await until { list.row(for: other) != nil }
        try await settle(h)
        // An ordinary render, so the reader tracks only what a settled render reads, not what building a header read
        h.model.toggleQuotedText(newest)
        try await settle(h)

        let before = h.controller.renderCount
        list.markReadLocally(other, through: F.now.addingTimeInterval(3600))
        #expect(list.applyOptimisticLabel(named: "Elsewhere", to: [other]) != nil)
        try await until { list.row(for: other)?.userLabelIDs.isEmpty == false }
        try await settle(h)
        #expect(h.controller.renderCount == before, "a change to another row re-runs at most the meta line")
        #expect(!h.controller.metaLabelView.stringValue.contains("Elsewhere"))
    }

    @Test func theOpenRowsLabelsUpdateTheMetaLine() async throws {
        let (h, _) = try await openListedThread()
        defer { h.close() }
        let list = try #require(h.router.active?.list)
        try await settle(h)
        let meta = h.controller.metaLabelView
        #expect(!meta.stringValue.contains("Clients"))

        #expect(list.applyOptimisticLabel(named: "Clients", to: [F.thread(1)]) != nil)
        try await until { meta.stringValue.contains("Clients") }
        #expect(meta.accessibilityLabel()?.contains("Clients") == true)
        #expect(!meta.isHidden)
    }

    /// Opens the fake store's first inbox conversation, so the reader's thread has a row in the active list.
    private func openListedThread() async throws -> (ReaderHarness, MessageKey) {
        let detail = F.conversation(1, count: 2)
        var bodies: [MessageKey: MessageContent] = [:]
        for m in detail.messages { bodies[m.id] = MessageContent(html: nil, text: "Plain body of \(m.id.rowID)") }
        let h = try await ReaderHarness.make(UITestSource(details: [detail], bodies: bodies), thread: detail.id)
        try await until { h.router.active?.list?.row(for: detail.id) != nil }
        let newest = try #require(detail.messages.last?.id)
        try await until { h.container(newest)?.plainBody != nil }
        return (h, newest)
    }

    /// Waits until the reader has stopped rendering, so later counts reflect only what a test changes.
    private func settle(_ h: ReaderHarness) async throws {
        var last = -1
        var quiet = 0
        var rounds = 0
        while quiet < 3, rounds < 100 {
            rounds += 1
            for _ in 0..<20 { await Task.yield() }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { done.resume() }
            }
            if h.controller.renderCount == last { quiet += 1 } else { quiet = 0 }
            last = h.controller.renderCount
        }
        #expect(quiet >= 3, "the reader kept rendering")
    }
}
