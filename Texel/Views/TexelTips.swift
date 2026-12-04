import SwiftUI
import TipKit

/// TipKit tips for things players tend to miss: small symbol buttons in the game menu and settings tucked inside a
/// game's page. Each tip shows once, where the feature is, and goes away for good when closed.
enum TexelTips {
    static func configure() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        // Test hooks: `-resetTips` shows every tip again; `-showAllTips` shows them all at once, ignoring their rules.
        if arguments.contains("-resetTips") { try? Tips.resetDatastore() }
        if arguments.contains("-showAllTips") { Tips.showAllTipsForTesting() }
        // Screenshot and device test runs keep the screen as the test expects it, and so do unit tests.
        let unitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if ScreenshotMode.isOn || unitTests || arguments.contains("-hideTips") { Tips.hideAllTipsForTesting() }
        #endif
        try? Tips.configure([.displayFrequency(.immediate)])
    }
}

/// On the game menu's ambient glow button.
struct AmbientGlowTip: Tip {
    var title: Text { Text("Ambient glow") }
    var message: Text? { Text("The game's colours light up the space around the picture. Tap to turn it on or off.") }
    var image: Image? { Image(systemName: "light.max") }
}

/// On the game menu's translate button.
struct TranslateTip: Tip {
    var title: Text { Text("Translate game text") }
    var message: Text? { Text("Texel reads the game's text and shows it in your language, right over the picture.") }
    var image: Image? { Image(systemName: "character.bubble") }
}

/// On a game's page.
struct TVTip: Tip {
    var title: Text { Text("Play on a TV") }
    var message: Text? { Text("Connect a TV by cable, or choose an AirPlay receiver in Screen Mirroring. The game plays on the TV and this device becomes the controller.") }
    var image: Image? { Image(systemName: "tv") }
}

/// On a game's page, for consoles with save files: players asked how to bring a save from another emulator and
/// didn't find the Save files button.
struct SaveFilesTip: Tip {
    var title: Text { Text("Bring your saves") }
    var message: Text? { Text("Tap Save files to import a save from your console or another emulator, or to export one.") }
    var image: Image? { Image(systemName: "externaldrive") }
}

/// On a DS game's page.
struct SidewaysTip: Tip {
    var title: Text { Text("Games played sideways") }
    var message: Text? { Text("For Brain Age and other DS games you hold like a book, turn on Hold sideways in this game's settings.") }
    var image: Image? { Image(systemName: "book") }
}
