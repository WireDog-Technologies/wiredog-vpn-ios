import UIKit

class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        // Portrait everywhere except the unfolded inner display of a folding iPhone.
        return DuoDevice.shared.supportedOrientations
    }
}
