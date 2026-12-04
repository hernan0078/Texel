import SwiftUI

/// Every console Texel organises games for. Order is release order and drives tab order.
enum GameSystem: String, Codable, CaseIterable, Identifiable {
    case nes, snes, genesis, gb, gbc, n64, ps1, gba, ps2, gamecube, nds, psp, wii, n3ds, vita, wiiu, dreamcast, nintendoSwitch

    var id: String { rawValue }

    var supportsAutoSave: Bool { supportsRewind }

    var controllerPortCount: Int {
        switch self {
        case .wiiu: 5 // One Wii U GamePad and up to four Pro Controllers.
        case .dreamcast, .gamecube, .wii, .n64: 4
        case .nes, .snes, .genesis, .ps1, .ps2: 2
        default: 1
        }
    }

    var supportsTouchMultiplayer: Bool { controllerPortCount > 1 }

    var name: String {
        switch self {
        case .dreamcast: "Dreamcast"
        case .nes: "NES"
        case .snes: "Super NES"
        case .genesis: "Genesis"
        case .gb: "Game Boy"
        case .gbc: "Game Boy Color"
        case .n64: "Nintendo 64"
        case .ps1: "PlayStation"
        case .gba: "Game Boy Advance"
        case .ps2: "PlayStation 2"
        case .gamecube: "GameCube"
        case .nds: "Nintendo DS"
        case .psp: "PSP"
        case .wii: "Wii"
        case .n3ds: "Nintendo 3DS"
        case .vita: "PlayStation Vita"
        case .wiiu: "Wii U"
        case .nintendoSwitch: "Nintendo Switch"
        }
    }

    /// Short tag for chips, tiles and the overlay.
    var tag: String {
        switch self {
        case .dreamcast: "DC"
        case .nes: "NES"
        case .snes: "SNES"
        case .genesis: "GEN"
        case .gb: "GB"
        case .gbc: "GBC"
        case .n64: "N64"
        case .ps1: "PS1"
        case .gba: "GBA"
        case .ps2: "PS2"
        case .gamecube: "GC"
        case .nds: "DS"
        case .psp: "PSP"
        case .wii: "WII"
        case .n3ds: "3DS"
        case .vita: "VITA"
        case .wiiu: "WII U"
        case .nintendoSwitch: "SWITCH"
        }
    }

    /// Two-stop gradient. Systems are spread across the brand's own arc of the hue wheel (teal through blue and
    /// violet to rose), so covers sit together and no system borrows its maker's colours.
    var colors: [Color] {
        let index = Double(GameSystem.allCases.firstIndex(of: self) ?? 0)
        let hue = 0.47 + 0.48 * index / Double(GameSystem.allCases.count - 1)
        return [
            Color(hue: hue, saturation: 0.62, brightness: 1.0),
            Color(hue: min(hue + 0.07, 1), saturation: 0.86, brightness: 0.50),
        ]
    }

    /// Width over height of this system's retail box, so a row of its box scans needs almost no cropping.
    var boxAspect: CGFloat {
        switch self {
        case .snes, .n64: 1.4
        case .gb, .gbc, .gba, .ps1, .dreamcast: 1.0
        case .nds, .n3ds: 1.1
        case .psp, .nintendoSwitch: 0.58
        case .nes, .genesis, .ps2, .gamecube, .wii, .vita, .wiiu: 0.71
        }
    }

    var supportsSaveStates: Bool { self != .wiiu && self != .vita && self != .nintendoSwitch }

    /// Continuous capture is enabled only on lightweight cores. New cores start with it off.
    var supportsRewind: Bool {
        switch self {
        case .nes, .snes, .genesis, .gb, .gbc, .gba, .ps1, .nds: true
        default: false
        }
    }

    var gradient: LinearGradient {
        LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
