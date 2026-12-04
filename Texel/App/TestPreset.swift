#if TEXEL_TEST_PRESET
import UIKit

/// Device-test builds only (compiled with TEXEL_TEST_PRESET): every launch turns on the settings being tested, so the
/// game opens ready to look at. Ambient glow on, the transparent (clear) controls on the console under test, and the app
/// held in landscape.
enum TestPreset {
    /// The console being tested; NES and SNES are light enough not to need it.
    static let systems: [GameSystem] = [.n64]

    static func apply() {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "ambientGlow")
        for system in systems {
            defaults.set(ControllerDisplay.overlay.rawValue, forKey: "controls.display." + system.rawValue)
            defaults.set(OverlayLook.clear.rawValue, forKey: "controls.look." + system.rawValue)
        }
    }
}

final class TestPresetDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        .landscape
    }
}
#endif
