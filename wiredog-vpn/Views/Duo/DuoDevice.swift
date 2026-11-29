import SwiftUI
import UIKit

/// Whether this iPhone folds, read from the system's hinge reporting so no model list is needed.
/// Everything stays false on iPhones without a hinge, which keeps their UI and rotation as before.
final class DuoDevice: ObservableObject {
    static let shared = DuoDevice()

    @Published private(set) var isFoldable = false
    private(set) var isUnfolded = false

    /// The unfolded inner display follows the device in every direction, including upside down
    /// so no way of holding it is left sideways. The outer display and other iPhones stay portrait.
    var supportedOrientations: UIInterfaceOrientationMask {
        isUnfolded ? .all : .portrait
    }

    @available(iOS 27.1, *)
    fileprivate func update(_ hinge: UIHinge) {
        let unfolded = hinge.status == .fullyOpen || hinge.status == .partiallyOpen
        let changed = unfolded != isUnfolded
        isUnfolded = unfolded
        if !isFoldable { isFoldable = true }
        if changed { refreshOrientations() }
    }

    private func refreshOrientations() {
        guard #available(iOS 16.0, *) else { return }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
        }
    }
}

/// Invisible view that reports the hinge to `DuoDevice`.
struct DuoHingeObserver: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        if #available(iOS 27.1, *) {
            view.addInteraction(UIHingeInteraction { _, update in
                // nil means there is no hinge to report, as on every non-folding iPhone.
                if let hinge = update.hinge { DuoDevice.shared.update(hinge) }
            })
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
