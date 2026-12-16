import AppKit
import Testing
@testable import MailUIMac

@MainActor
struct OverlayInputLineKeeperTests {
    private func makeField() -> (host: NSView, field: NSTextField) {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let field = NSTextField(frame: host.bounds)
        host.addSubview(field)
        return (host, field)
    }

    @Test func aWatchWhoseHostIsGoneIsDroppedOnTheNextWatch() throws {
        weak var goneHost: NSView?
        weak var goneField: NSTextField?
        var countWithBoth = 0
        autoreleasepool {
            let (host, field) = makeField()
            goneHost = host
            goneField = field
            OverlayInputLineKeeper.watch(field)
            countWithBoth = OverlayInputLineKeeper.watchCount
        }
        try #require(goneHost == nil && goneField == nil)

        let (host, field) = makeField()
        OverlayInputLineKeeper.watch(field)
        #expect(OverlayInputLineKeeper.watchCount <= countWithBoth, "the released host's watch is not kept alongside the new one")
        host.removeFromSuperview()
    }

    @Test func aHostWhoseFieldIsGoneCanBeWatchedAgain() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        weak var goneField: NSTextField?
        autoreleasepool {
            let field = NSTextField(frame: host.bounds)
            host.addSubview(field)
            goneField = field
            OverlayInputLineKeeper.watch(field)
            field.removeFromSuperview()
        }
        try #require(goneField == nil)
        let countBefore = OverlayInputLineKeeper.watchCount

        let replacement = NSTextField(frame: host.bounds)
        host.addSubview(replacement)
        OverlayInputLineKeeper.watch(replacement)
        #expect(OverlayInputLineKeeper.watchCount <= countBefore, "the dead watch is replaced, not added to")

        host.frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        #expect(host.frame.height == replacement.intrinsicContentSize.height,
                "the new field's host is kept to one line, which needs a live watch")
    }
}
