import MailModel
import MailRender
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MessageWebViewTests {
    private typealias Key = MessageWebView.Coordinator.LoadKey

    private func rendered(_ html: String) throws -> RenderedMessage {
        guard case .html(let message) = MessageRenderer().render(MessageContent(html: html, text: nil)) else {
            throw Unexpected.notHTML
        }
        return message
    }

    private enum Unexpected: Error { case notHTML }

    @Test func aMessageLoadsOnceUntilItsContentOrTextScaleChanges() throws {
        let coordinator = MessageWebView.Coordinator()
        let one = try rendered("<p>one</p>")
        let first = try #require(coordinator.document(for: one, textScale: 100))
        #expect(first.contains("-webkit-text-size-adjust:100%"))
        #expect(coordinator.document(for: one, textScale: 100) == nil, "an unchanged message is not reloaded")
        #expect(coordinator.loadedKey == Key(hash: one.contentHash, scale: 100))

        let larger = try #require(coordinator.document(for: one, textScale: 130))
        #expect(larger.contains("-webkit-text-size-adjust:130%"))
        #expect(coordinator.document(for: one, textScale: 130) == nil)

        let two = try rendered("<p>two</p>")
        #expect(two.contentHash != one.contentHash)
        #expect(coordinator.document(for: two, textScale: 130) != nil)
        #expect(coordinator.loadedKey == Key(hash: two.contentHash, scale: 130))
    }

    @Test func repeatedContentCrashesReloadTwiceThenFail() throws {
        let coordinator = MessageWebView.Coordinator()
        var failures = 0
        coordinator.onFailed = { failures += 1 }
        #expect(coordinator.documentAfterCrash() == nil, "nothing loaded yet, nothing to reload")
        #expect(failures == 0)

        let one = try rendered("<p>one</p>")
        _ = try #require(coordinator.document(for: one, textScale: 120))
        let reload = try #require(coordinator.documentAfterCrash())
        #expect(reload.contains("-webkit-text-size-adjust:120%"), "a reload keeps the text scale")
        #expect(coordinator.documentAfterCrash() != nil)
        #expect(failures == 0)
        #expect(coordinator.documentAfterCrash() == nil)
        #expect(failures == 1)
        #expect(coordinator.documentAfterCrash() == nil)
        #expect(failures == 1, "the failure is reported once")

        let two = try rendered("<p>two</p>")
        _ = try #require(coordinator.document(for: two, textScale: 120))
        #expect(coordinator.crashReloads == 0, "new content gets a new budget")
        #expect(coordinator.documentAfterCrash() != nil)
    }
}
