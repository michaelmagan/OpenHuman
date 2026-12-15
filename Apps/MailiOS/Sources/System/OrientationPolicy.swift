import SwiftUI
import UIKit

/// Which orientations the app accepts right now. Every screen is portrait except the calendar, whose seven-day
/// week is the landscape layout. The Info.plist lists all the orientations the app may ever use; the app delegate
/// narrows them, and `UIWindowScene.requestGeometryUpdate` turns the phone back when landscape is withdrawn.
@MainActor
enum OrientationPolicy {
    private(set) static var allowsLandscape = false

    static var mask: UIInterfaceOrientationMask { mask(allowingLandscape: allowsLandscape) }

    static func mask(allowingLandscape: Bool) -> UIInterfaceOrientationMask {
        allowingLandscape ? [.portrait, .landscapeLeft, .landscapeRight] : .portrait
    }

    static func setAllowsLandscape(_ allowed: Bool) {
        guard allowed != allowsLandscape else { return }
        allowsLandscape = allowed
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        var controller = scene.keyWindow?.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }
        if !allowed { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in } }
    }
}

@MainActor
final class PhoneAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?)
        -> UIInterfaceOrientationMask {
        OrientationPolicy.mask
    }
}
