import AppKit
import MailTheme
import SwiftUI
import Testing
@testable import MailUI
@testable import MailUIMac

@MainActor
@Suite struct AppZoomWholeAppTests {
    @Test func aDraftPictureIsDrawnAtTheZoomAndKeepsItsStoredSize() {
        let attachment = InlineImageAttachment()
        attachment.size = CGSize(width: 200, height: 100)
        attachment.zoom = 2
        #expect(attachment.shownSize(line: 1_000, container: nil, style: nil) == CGSize(width: 400, height: 200))
        #expect(attachment.shownSize(line: 300, container: nil, style: nil).width <= 300, "still fits the line")
        #expect(attachment.size == CGSize(width: 200, height: 100), "the stored size is unchanged")
        let resized = attachment.resized(to: CGSize(width: 100, height: 50))
        #expect(resized.zoom == 2)
        #expect(resized.size == CGSize(width: 100, height: 50))
    }

    @Test func theComposerBridgeDrawsPicturesAtTheZoomItIsGiven() {
        #expect(AttributedBridge(theme: .light, imageZoom: 1.5).imageZoom == 1.5)
        #expect(AttributedBridge(theme: .light, imageZoom: 0).imageZoom == 1, "a level that is not a zoom is ignored")
    }

    // The window lies off every screen, so no screen clamps its size or moves it and the sizes are exact on any Mac.
    // Why `setFrame`: AppKit moves a titled window it creates off-screen onto the main screen, and `setFrame` does not.
    @Test func aZoomStepScalesAWindowKeepsItsTopLeftAndNeverGoesBelowTheMinimum() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 560),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let offScreen = window.frameRect(forContentRect: NSRect(x: -6_000, y: -6_000, width: 800, height: 560))
        window.setFrame(offScreen, display: false)
        #expect(window.frame.minX == -6_000)
        #expect(WindowZoomFit.screen(holding: window.frame) == nil)
        let top = window.frame.maxY
        let minimum = NSSize(width: 800, height: 560)
        WindowZoomFit.rescale(window, by: 1.5, contentMinimum: minimum)
        #expect(window.contentRect(forFrameRect: window.frame).size == NSSize(width: 1_200, height: 840))
        #expect(window.frame.maxY == top)
        #expect(window.frame.minX == -6_000)
        WindowZoomFit.rescale(window, by: 0.5, contentMinimum: minimum)
        #expect(window.contentRect(forFrameRect: window.frame).size == minimum, "never below the minimum")
        WindowZoomFit.grow(window, toContentMinimum: NSSize(width: 1_000, height: 700))
        #expect(window.contentRect(forFrameRect: window.frame).size == NSSize(width: 1_000, height: 700))
    }

    @Test func textStylesTakeTheMacSizesWhenZoomed() {
        #expect(Font.zoomed(.caption) == Font.caption, "at actual size a text style is the system's own")
        #expect(Font.zoomed(.headline) == Font.headline)
        let headline = Font.macMetrics(.headline)
        #expect(headline.size == 13)
        #expect(headline.weight == .bold)
        #expect(Font.macMetrics(.title2).size == 17)
    }
}
