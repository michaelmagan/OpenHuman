import Foundation
import Observation
import OpenHumanCore
import Testing
@testable import MailFeatures

@Suite struct AppZoomTests {
    @Test func stepsRunFromEightyToTwoHundredPercent() {
        #expect(AppZoom.steps.map(AppZoom.percent) == ["80%", "90%", "100%", "110%", "125%", "150%", "175%", "200%"])
        let zoom = AppZoom(defaults: nil)
        #expect(zoom.factor == 1 && zoom.isActualSize && zoom.percentText == "100%")
    }

    @Test func zoomInAndOutStopAtTheEnds() {
        let zoom = AppZoom(defaults: nil)
        zoom.zoomIn()
        zoom.zoomIn()
        #expect(zoom.factor == 1.25)
        for _ in 0..<10 { zoom.zoomIn() }
        #expect(zoom.factor == 2 && !zoom.canZoomIn && zoom.canZoomOut && zoom.percentText == "200%")
        for _ in 0..<10 { zoom.zoomOut() }
        #expect(zoom.factor == 0.8 && !zoom.canZoomOut && zoom.canZoomIn && zoom.percentText == "80%")
        zoom.reset()
        #expect(zoom.isActualSize)
    }

    @Test func onlyAStepCanBeSet() {
        let zoom = AppZoom(defaults: nil)
        zoom.set(1.5)
        #expect(zoom.factor == 1.5)
        zoom.set(1.3)
        #expect(zoom.factor == 1.5, "only a step")
        zoom.set(.nan)
        #expect(zoom.factor == 1.5)
    }

    @Test func theLevelIsKeptAcrossLaunches() {
        let defaults = ScopedDefaults("dev.openhuman.mail.tests.zoom")
        defer { defaults.cleanup() }
        let zoom = AppZoom(defaults: defaults)
        zoom.zoomIn()
        #expect(AppZoom(defaults: defaults).factor == 1.1, "kept across launches")
        defaults.set(7.0, forKey: AppZoom.key)
        #expect(AppZoom(defaults: defaults).factor == 1, "an unknown stored value is ignored")
    }

    @Test func aLevelSetWithoutSavingIsNotKept() {
        let defaults = ScopedDefaults("dev.openhuman.mail.tests.zoom")
        defer { defaults.cleanup() }
        let zoom = AppZoom(defaults: defaults)
        zoom.set(1.5, saving: false)
        #expect(zoom.factor == 1.5)
        #expect(AppZoom(defaults: defaults).factor == 1, "a render's level is not saved")
    }

    @Test func theEarlierReaderTextZoomBecomesTheAppZoom() {
        let defaults = ScopedDefaults("dev.openhuman.mail.tests.zoom")
        defer { defaults.cleanup() }
        defaults.set(1.25, forKey: AppZoom.earlierReaderKey)
        #expect(AppZoom(defaults: defaults).factor == 1.25, "the reader size someone chose carries over")
        defaults.set(0.9, forKey: AppZoom.key)
        #expect(AppZoom(defaults: defaults).factor == 0.9, "once set, the app zoom wins")
    }

    @Test func aChangeIsObserved() {
        let zoom = AppZoom(defaults: nil)
        final class Flag: @unchecked Sendable { var changed = false }
        let flag = Flag()
        withObservationTracking {
            _ = zoom.factor
        } onChange: {
            flag.changed = true
        }
        zoom.set(1)
        #expect(!flag.changed, "setting the same level is no change")
        zoom.zoomIn()
        #expect(flag.changed)
    }

    @Test func lengthsScaleToTheNearestHalfPoint() {
        let zoom = AppZoom(defaults: nil)
        #expect(zoom.scale(13) == 13)
        zoom.set(1.1)
        #expect(zoom.scale(13) == 14.5)
        zoom.set(0.8)
        #expect(zoom.scale(11) == 9)
    }
}
