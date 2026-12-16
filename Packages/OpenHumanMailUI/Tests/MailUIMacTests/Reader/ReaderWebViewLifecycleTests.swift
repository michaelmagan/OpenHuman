import AppKit
import MailModel
import MailRender
import Testing
import WebKit
@testable import MailUIMac

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ReaderWebViewLifecycleTests {
    typealias F = UIFixtures

    private struct NotHTML: Error {}

    private func html(_ body: String) throws -> RenderedMessage {
        guard case .html(let message) = MessageRenderer().render(MessageContent(html: body, text: nil)) else {
            throw NotHTML()
        }
        return message
    }

    @Test func repeatedContentCrashesReloadTwiceThenReportOnce() async throws {
        let webKit = ReaderWebKit()
        await webKit.prepare()
        let message = try html("<p>one</p>")
        let view = try #require(ReaderWebView.make(for: message, width: 600, webKit: webKit))
        defer { webKit.pool.recycle(view) }
        var failures = 0
        view.onContentFailed = { failures += 1 }
        try await Reports.heights(of: view).wait { view.isShown }
        let loads = view.loadCount

        view.contentProcessTerminated()
        view.contentProcessTerminated()
        #expect(view.loadCount == loads + ReaderWebView.maxCrashReloads)
        #expect(failures == 0)
        view.contentProcessTerminated()
        #expect(view.loadCount == loads + ReaderWebView.maxCrashReloads, "the third crash does not reload")
        #expect(failures == 1)
        view.contentProcessTerminated()
        #expect(view.loadCount == loads + ReaderWebView.maxCrashReloads)
        #expect(failures == 1, "the failure is reported once")

        view.load(message, width: 600, zoom: 1)
        #expect(view.crashReloads == 0, "a new load gets a new budget")
        let reloaded = view.loadCount
        view.contentProcessTerminated()
        #expect(view.loadCount == reloaded + 1)
        #expect(failures == 1)
    }

    @Test func aViewRecycledIntoAFullPoolIsDiscardedWithoutABlankLoad() async throws {
        let webKit = ReaderWebKit()
        await webKit.prepare()
        let message = try html("<p>one</p>")
        var views: [ReaderWebView] = []
        for _ in 0...ReaderWebViewPool.capacity {
            views.append(try #require(ReaderWebView.make(for: message, width: 600, webKit: webKit)))
        }
        #expect(Set(views.map { ObjectIdentifier($0) }).count == ReaderWebViewPool.capacity + 1)
        let extra = views.removeLast()
        for view in views { webKit.pool.recycle(view) }
        #expect(webKit.pool.idle.count == ReaderWebViewPool.capacity)

        let host = NSView()
        host.addSubview(extra)
        let owner = RecordingOwner()
        extra.owner = owner
        var failures = 0
        extra.onContentFailed = { failures += 1 }
        #expect(extra.currentNavigation != nil && extra.owner === owner)
        let loads = extra.loadCount
        webKit.pool.recycle(extra)

        #expect(webKit.pool.idle.count == ReaderWebViewPool.capacity)
        #expect(!webKit.pool.idle.contains { $0 === extra })
        #expect(extra.rendered == nil && extra.owner == nil && extra.superview == nil)
        #expect(extra.currentNavigation == nil, "no blank page is loaded into a view that is freed")
        #expect(extra.loadCount == loads)
        extra.contentProcessTerminated()
        #expect(extra.loadCount == loads, "a late crash callback finds no content to reload")
        #expect(failures == 0)
    }

    @Test func memoryPressureEmptiesThePoolAndANewViewStillRenders() async throws {
        let webKit = ReaderWebKit()
        await webKit.prepare()
        let message = try html("<p>one</p><p>two</p>")
        let first = try #require(ReaderWebView.make(for: message, width: 600, webKit: webKit))
        let second = try #require(ReaderWebView.make(for: message, width: 600, webKit: webKit))
        webKit.pool.recycle(first)
        webKit.pool.recycle(second)
        #expect(webKit.pool.idle.count == 2)
        let key = ReaderWebView.cacheKey(hash: message.contentHash ^ 0x5eed, width: 600, zoom: 1)
        ReaderWebView.heightCache.insert(120, for: key)

        webKit.handleMemoryPressure()

        #expect(webKit.pool.idle.isEmpty)
        #expect(ReaderWebView.heightCache.peek(key) == nil)
        let created = webKit.pool.created
        let view = try #require(ReaderWebView.make(for: message, width: 600, webKit: webKit))
        defer { webKit.pool.recycle(view) }
        #expect(view !== first && view !== second)
        #expect(webKit.pool.created == created + 1)
        try await Reports.heights(of: view).wait { view.isShown }
        #expect(view.rendered?.contentHash == message.contentHash)
    }

    @Test func theReaderShowsANoticeWhenTheBodyKeepsCrashing() async throws {
        let detail = F.conversation(41, count: 1)
        let key = detail.messages[0].id
        let h = try await ReaderHarness.make(UITestSource(details: [detail], bodies: [key: MessageContent(html: "<p>hi</p>", text: nil)]),
                                             thread: detail.id)
        defer { h.close() }
        let web = try await h.shownWebView(key)
        for _ in 0..<ReaderWebView.maxCrashReloads {
            web.contentProcessTerminated()
        }
        #expect(h.container(key)?.htmlBody?.current === web, "a crash within the budget reloads in place")
        web.contentProcessTerminated()

        #expect(h.container(key)?.htmlBody == nil)
        #expect(web.superview == nil && web.rendered == nil)
        #expect(subviews(of: NSTextField.self, in: h.controller.view).contains { $0.stringValue == "Couldn't show this message." })
        #expect(subviews(of: ReaderWebView.self, in: h.controller.view).isEmpty)
    }
}
