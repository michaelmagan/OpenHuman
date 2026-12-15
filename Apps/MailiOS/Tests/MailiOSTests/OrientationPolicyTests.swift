import Testing
import UIKit
@testable import OpenHumanMail

@MainActor
struct OrientationPolicyTests {
    @Test func portraitOnlyUnlessLandscapeIsAllowed() {
        #expect(OrientationPolicy.mask(allowingLandscape: false) == .portrait)
        let sideways = OrientationPolicy.mask(allowingLandscape: true)
        #expect(sideways.contains(.portrait) && sideways.contains(.landscapeLeft) && sideways.contains(.landscapeRight))
        #expect(!sideways.contains(.portraitUpsideDown))
    }
}
