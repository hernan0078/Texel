import SwiftUI

/// The colours of a built-in on-screen controller. Which buttons exist, and where, comes from the system's `PadSpec`.
struct PadStyle: Identifiable, Equatable {
    var id: String
    var name: String
    var isPro: Bool
    /// Two-stop shell gradient, or nil for no shell (buttons float over the background).
    var shell: [Color]?
    /// The right-hand Joy-Con's colours when it differs from the left one (`shell`); the Switch only.
    var rightShell: [Color]?
    var shellCorner: CGFloat = 36
    var dpad: Color
    var face: Color
    var faceText: Color
    var key: Color
    var keyText: Color
    /// Lettering printed on the shell, used when labels sit beside the buttons.
    var label: Color
    /// Start and Select as small tilted pills with their names printed underneath.
    var slantedKeys = false
    /// Face-button letters printed beside the buttons instead of on them.
    var labelsOutside = false
    /// Buttons use the brand gradient instead of a flat colour.
    var gradientFaces = false
    /// Original-hardware skins colour each button the way the console did; the others use one colour for all.
    var usesButtonColors = false
    var translucentResin = false
    /// Per-button colours by label, for finishes whose buttons differ from the system's usual ones.
    var faceFill: [String: Color] = [:]
    var faceInk: [String: Color] = [:]
    var stick: Color = Color(hex: 0x3A3C44)
    /// Gaming-handheld lights: a rainbow ring round each stick that turns slowly and breathes.
    var rgbLights = false

    /// The console's own buttons in white plastic with grey letters, for the full-screen overlay's White look.
    func whiteButtons(for system: GameSystem) -> PadStyle {
        var s = self
        let white = Color(hex: 0xF3F4F6), ink = Color(hex: 0x7E838D)
        s.dpad = Color(hex: 0xEEEFF2); s.face = white; s.faceText = ink
        s.key = white; s.keyText = ink; s.stick = Color(hex: 0xF4F5F7)
        s.translucentResin = false; s.rgbLights = false
        // Every face button white too, whatever colour the console gave it.
        s.faceFill = [:]; s.faceInk = [:]
        for face in PadSpec.spec(for: system).faces { s.faceFill[face.label] = white; s.faceInk[face.label] = ink }
        return s
    }

    static func == (a: PadStyle, b: PadStyle) -> Bool { a.id == b.id && a.name == b.name }

    static let texel = PadStyle(
        id: "texel", name: "Texel", isPro: false,
        shell: nil, dpad: .white.opacity(0.18), face: .white.opacity(0.2), faceText: .white,
        key: .white.opacity(0.16), keyText: .white, label: .white, stick: .white.opacity(0.2))

    static let duo = PadStyle(
        id: "duo", name: "Duo graphite", isPro: false,
        shell: [Color(hex: 0x263847), Color(hex: 0x111B25)],
        dpad: Color(hex: 0x425768), face: Color(hex: 0x9BD8E6), faceText: Color(hex: 0x11232C),
        key: Color(hex: 0x405361), keyText: .white, label: .white)

    static let midnight = PadStyle(
        id: "midnight", name: "Midnight", isPro: true,
        shell: [Color(hex: 0x1A1D2A), Color(hex: 0x07080D)],
        dpad: Color(hex: 0x2B3044), face: Theme.u, faceText: .white,
        key: Color(hex: 0x2B3044), keyText: .white, label: .white, gradientFaces: true)

    static let clear = PadStyle(
        id: "clear", name: "Clear", isPro: true,
        shell: [.white.opacity(0.2), .white.opacity(0.07)],
        dpad: .black.opacity(0.55), face: .black.opacity(0.55), faceText: .white,
        key: .black.opacity(0.45), keyText: .white, label: .white, stick: .black.opacity(0.5))

    static let sorbet = PadStyle(
        id: "sorbet", name: "Sorbet", isPro: true,
        shell: [Color(hex: 0xFF8FB6), Color(hex: 0xE2588E)],
        dpad: Color(hex: 0x0E5F68), face: Color(hex: 0x17A5A8), faceText: .white,
        key: Color(hex: 0x0E5F68), keyText: .white, label: .white, stick: Color(hex: 0x0E5F68))

    /// The skin modelled on a system's own controller: its shell colour, button colours and lettering.
    static func original(for system: GameSystem) -> PadStyle {
        func make(
            shell: [UInt32], corner: CGFloat = 36, dpad: UInt32, face: UInt32, faceText: UInt32 = 0xFFFFFF,
            key: UInt32, keyText: UInt32 = 0xFFFFFF, label: UInt32, slanted: Bool = false, outside: Bool = false, stick: UInt32 = 0x3A3C44
        ) -> PadStyle {
            PadStyle(
                id: "original", name: originalName(for: system), isPro: false,
                shell: shell.map { Color(hex: $0) }, shellCorner: corner, dpad: Color(hex: dpad), face: Color(hex: face),
                faceText: Color(hex: faceText), key: Color(hex: key), keyText: Color(hex: keyText), label: Color(hex: label),
                slantedKeys: slanted, labelsOutside: outside, usesButtonColors: true, stick: Color(hex: stick))
        }
        switch system {
        case .nes:
            return make(shell: [0xD9D8D4, 0xBEBDB9], corner: 16, dpad: 0x1B1B1E, face: 0xD8392F, key: 0x3A3A3E, label: 0xD8392F, outside: true)
        case .snes:
            // Letters are printed on the face plate beside the buttons, not on them.
            return make(shell: [0xD3CFD8, 0xB7B2BF], corner: 60, dpad: 0x55565D, face: 0x4B3FA8, key: 0x5A5A63, label: 0x6E6A7A, slanted: true, outside: true)
        case .genesis:
            // Smooth satin black, letters moulded into the caps, a pale START pill in a dark slot.
            return make(shell: [0x2C2C2F, 0x141415], corner: 54, dpad: 0x2B2B2E, face: 0x2A2A2D, faceText: 0xE2403A,
                        key: 0xB9BABF, keyText: 0x26262A, label: 0xC9CACF)
        case .gb:
            return make(shell: [0xCFCCC2, 0xB2AFA6], corner: 30, dpad: 0x26262A, face: 0xA3215F, key: 0x86838B, label: 0x2B2F86, slanted: true, outside: true)
        case .gbc:
            // A and B and the d-pad arrows are moulded into the dark buttons, not printed beside them.
            return make(shell: [0x8257E0, 0x5631AE], dpad: 0x26232F, face: 0x26232F, faceText: 0xD9CCFF, key: 0x26232F, keyText: 0xD9CCFF, label: 0xE4DAFF, slanted: true)
        case .n64:
            return make(shell: [0xD4D4D8, 0xB2B2B8], corner: 48, dpad: 0x86878E, face: 0x1C5FD6, key: 0xC8232B, label: 0x55555C, stick: 0xE6E7EC)
        case .dreamcast, .ps1:
            return make(shell: [0xC6C7CD, 0xA4A6AE], corner: 50, dpad: 0x2B2C31, face: 0x2B2C31, key: 0x2B2C31, label: 0x4A4C55)
        case .gba:
            return make(shell: [0x5D58C2, 0x3B3690], corner: 44, dpad: 0xDCDDE6, face: 0xDCDDE6, faceText: 0x3B3690, key: 0xC4C6D4, keyText: 0x3B3690, label: 0xFFFFFF)
        case .ps2:
            return make(shell: [0x24252B, 0x0C0D10], corner: 50, dpad: 0x3A3C44, face: 0x3A3C44, key: 0x3A3C44, label: 0xD8D9DE)
        case .gamecube:
            return make(shell: [0x5E52C8, 0x3E3496], corner: 52, dpad: 0xCDCED6, face: 0x19A974, key: 0x8D8FA0, label: 0xFFFFFF, stick: 0xD2D3DA)
        case .nds:
            // Platinum DS Lite: pale silver controls ringed in dark grey, dark grey letters.
            return make(shell: [0xE5E7EC, 0xC3C6CE], corner: 30, dpad: 0xD3D5DA, face: 0xCDCFD5, faceText: 0x50535C, key: 0xCDCFD5,
                        keyText: 0x50535C, label: 0x5B5E68)
        case .psp, .vita:
            // Piano black: glossy black plastic, black buttons with grey symbols and printed names.
            return make(shell: [0x1C1D21, 0x050506], corner: 60, dpad: 0x17181B, face: 0x141518, faceText: 0xB4B6BD, key: 0x17181B,
                        keyText: 0xC8CAD0, label: 0xC8CAD0, stick: 0x2A2B30)
        case .wii:
            // Gloss white with pale caps and light grey lettering, as on the Remote.
            return make(shell: [0xF8F8FA, 0xE1E2E8], corner: 28, dpad: 0xF1F2F5, face: 0xF4F5F8, faceText: 0x8E9198, key: 0xF4F5F8,
                        keyText: 0x8E9198, label: 0x8A90A0, stick: 0xF6F7F9)
        case .n3ds:
            // Aqua Blue: the cross and the buttons in the shell's own blue with pale letters, the Circle Pad a pale
            // lavender disc.
            return make(shell: [0x2191BD, 0x0F5F84], corner: 30, dpad: 0x2797C4, face: 0x2797C4, faceText: 0xE6F4FA, key: 0x1A7FA9,
                        label: 0xE6F4FA, stick: 0xC8C9DA)
        case .wiiu:
            // The GamePad in piano black: glossy black plastic, black caps with grey lettering.
            return make(shell: [0x1C1D21, 0x050506], corner: 40, dpad: 0x17181B, face: 0x141518, faceText: 0xB4B6BD, key: 0x17181B,
                        keyText: 0xC8CAD0, label: 0xC8CAD0, stick: 0x2A2B30)
        case .nintendoSwitch:
            // Neon Blue (left) and Neon Red (right) Joy-Con: black buttons and sticks with white letters, minus and
            // plus moulded in black.
            var style = make(shell: [0x22C3EE, 0x069CCB], corner: 56, dpad: 0x2A2B2F, face: 0x1F2023, faceText: 0xF0F0F2, key: 0x2C2D31,
                             keyText: 0xD5D6DA, label: 0x1C1D20, stick: 0x26272B)
            style.rightShell = [Color(hex: 0xFF5849), Color(hex: 0xE53B2C)]
            return style
        }
    }

    private static func originalName(for system: GameSystem) -> String {
        switch system {
        case .dreamcast, .gb, .ps1, .n64: "Classic Gray"
        case .gba: "Indigo"
        case .gbc: "Grape"
        case .genesis, .ps2: "Carbon Black"
        case .wii: "Porcelain White"
        case .nes: "Classic Two-Tone"
        case .snes: "Lavender"
        case .gamecube: "Indigo"
        case .nds: "Platinum"
        case .psp, .vita: "Piano Black"
        case .n3ds: "Aqua Blue"
        case .wiiu: "Piano Black"
        case .nintendoSwitch: "Neon Blue and Red"
        }
    }

    static let legacy = [duo, texel, midnight, clear, sorbet]

    /// One of the older themes moulded as the console's own controller: the original's housing and layout in the
    /// theme's palette. It keeps the theme's id and name, so existing selections carry over.
    static func themed(_ theme: PadStyle, on original: PadStyle, system: GameSystem) -> PadStyle {
        var style = original
        style.id = theme.id
        style.name = theme.name
        style.isPro = theme.isPro
        func hex(_ value: UInt32) -> Color { Color(hex: value) }
        let palette: (shell: [UInt32], dpad: UInt32, face: UInt32, text: UInt32, key: UInt32, label: UInt32, stick: UInt32, clear: Bool)
        switch theme.id {
        case "duo": palette = ([0x2C4152, 0x111B25], 0x425768, 0x9BD8E6, 0x11232C, 0x405361, 0xD7E6EE, 0x425768, false)
        case "texel": palette = ([0x1B1C22, 0x060608], 0x2E3038, 0x59D0CA, 0x0D2B2A, 0x2E3038, 0xC9CBD3, 0x2E3038, false)
        case "midnight": palette = ([0x1E2231, 0x07080D], 0x2B3044, 0x5B5BF0, 0xFFFFFF, 0x2B3044, 0xC5C9DC, 0x2B3044, false)
        case "clear": palette = ([0x7A7F8A, 0x2F323A], 0x2E2C34, 0x2E2C34, 0xE6E1EE, 0x2E2C34, 0xEEE8F8, 0x3A3842, true)
        default: palette = ([0xFF8FB6, 0xE2588E], 0x0E5F68, 0x17A5A8, 0xFFFFFF, 0x0E5F68, 0xFFFFFF, 0x0E5F68, false)
        }
        style.shell = palette.shell.map(hex)
        style.dpad = hex(palette.dpad)
        style.face = hex(palette.face); style.faceText = hex(palette.text)
        style.key = hex(palette.key); style.keyText = .white
        style.label = hex(palette.label)
        style.stick = hex(palette.stick)
        style.translucentResin = palette.clear
        // Every face button takes the theme's colour, whatever the console's own buttons were.
        for face in PadSpec.spec(for: system).faces {
            style.faceFill[face.label] = hex(palette.face)
            style.faceInk[face.label] = hex(palette.text)
        }
        if system == .snes {
            // Two tones, as on the Super NES pad: X and Y pale, A and B deep, in the theme's colour.
            let base = hex(palette.face)
            for label in ["X", "Y"] {
                style.faceFill[label] = base.mix(with: .white, by: palette.clear ? 0.38 : 0.45)
                style.faceInk[label] = base.mix(with: .black, by: 0.45)
            }
            for label in ["A", "B"] {
                style.faceFill[label] = base.mix(with: .black, by: palette.clear ? 0.05 : 0.18)
                style.faceInk[label] = .white
            }
        }
        return style
    }

    static func choices(for system: GameSystem) -> [PadStyle] {
        let original = original(for: system)
        do {
            let colors: [(String, UInt32, UInt32)] = [
                ("Teal", 0x39BFAF, 0x087977), ("Blue", 0x538CE1, 0x244C99), ("Purple", 0xA17ADD, 0x61429E)
            ]
            // The DS's solid finishes take their colours from the Texel icon's aqua, violet and blue panels.
            let iconColors: [(String, UInt32, UInt32)] = [
                ("Teal", 0x59D0CA, 0x2BA6B7), ("Purple", 0x885CE7, 0x6653BC), ("Blue", 0x4F7DF0, 0x375FDC)
            ]
            // Translucent shells glow: vivid resin, deep at the rim.
            let crystal: [(String, UInt32, UInt32)] = [
                ("Teal", 0x16C4BB, 0x06636B), ("Purple", 0x9A2EFF, 0x4A0CA6), ("Blue", 0x3478FF, 0x1336A8)
            ]
            func finish(_ color: (name: String, light: UInt32, dark: UInt32), clear: Bool) -> PadStyle {
                var style = original
                let hue = color.name.lowercased()
                style.id = clear ? "clear-\(hue)" : "solid-\(hue)"
                style.name = clear ? String(format: "Translucent %@".localized, color.name.localized) : color.name
                style.shell = [Color(hex: color.light), Color(hex: color.dark)]
                // Both Joy-Con in the same plastic.
                style.rightShell = nil
                // Printing on the shell must read against it: dark ink on light plastic, white on deep colours.
                style.label = clear ? Color(hex: 0xEEE8F8) : (Color(hex: color.light).luminance < 0.55 ? .white : Color(hex: 0x141A30))
                style.translucentResin = clear
                if clear {
                    // Letters sit on the caps, as on the crystal shells.
                    // The Super NES keeps its letters on the face plate.
                    style.labelsOutside = system == .snes
                    // Charcoal buttons with pale lettering, as on the crystal shells. The N64 keeps its coloured faces.
                    let charcoal = Color(hex: 0x3A3542), letter = Color(hex: 0xE6E1EE)
                    style.dpad = charcoal; style.key = charcoal; style.keyText = letter; style.stick = Color(hex: 0x4A4553)
                    style.face = charcoal; style.faceText = letter
                    if system == .genesis {
                        // The Genesis's cross and A/B/C are moulded in the shell's own colour, a little lighter than
                        // the ring and pod they sit in.
                        let moulded = Color(hex: color.dark).mix(with: Color(hex: color.light), by: 0.3)
                        style.dpad = moulded; style.face = moulded
                    }
                }
                return style
            }
            let solid: [PadStyle] = switch system {
            case .gba, .gbc: colors.map { finish($0, clear: false) }
            case .nds: iconColors.map { finish($0, clear: false) }
            default: []
            }
            // Other finishes the console itself came in.
            var variants: [PadStyle] = []
            switch system {
            case .snes:
                // The Super Famicom and European pad: lighter grey, four coloured buttons.
                var famicom = original
                famicom.id = "super-famicom"
                famicom.name = "Super Famicom"
                famicom.shell = [Color(hex: 0xDCDBDF), Color(hex: 0xBEBDC3)]
                famicom.faceFill = ["A": Color(hex: 0xD0313B), "B": Color(hex: 0xE9BE2E), "X": Color(hex: 0x2C4FB5), "Y": Color(hex: 0x23934A)]
                famicom.faceInk = ["A": .white, "B": .white, "X": .white, "Y": .white]
                variants = [famicom]
            case .n3ds:
                // Purple RGB (first of a new set, tried on the 3DS): purple plastic, dark buttons with pale letters, and a
                // rainbow light ring round the Circle Pad, as on gaming handhelds.
                var rgb = original
                rgb.id = "rgb-purple"
                rgb.name = "Purple RGB"
                rgb.shell = [Color(hex: 0x7C4FE2), Color(hex: 0x3F2190)]
                rgb.dpad = Color(hex: 0x241F2E); rgb.face = Color(hex: 0x241F2E); rgb.faceText = Color(hex: 0xEDE6FF)
                rgb.key = Color(hex: 0x2B2537); rgb.keyText = Color(hex: 0xEDE6FF); rgb.label = Color(hex: 0xEAE1FF)
                rgb.stick = Color(hex: 0x2C2735)
                rgb.rgbLights = true
                // Blue RGB: the same, in blue plastic.
                var blue = rgb
                blue.id = "rgb-blue"
                blue.name = "Blue RGB"
                blue.shell = [Color(hex: 0x3F7FEE), Color(hex: 0x1C3FA6)]
                blue.label = Color(hex: 0xE3ECFF)
                variants = [rgb, blue]
            case .nintendoSwitch:
                // Grey Joy-Con, and a pair in the Texel icon's aqua and violet.
                var gray = original
                gray.id = "gray"
                gray.name = "Gray"
                gray.shell = [Color(hex: 0x9C9EA3), Color(hex: 0x7A7C81)]
                gray.rightShell = nil
                var texel = original
                texel.id = "texel"
                texel.name = "Texel"
                texel.shell = [Color(hex: 0x59D0CA), Color(hex: 0x2BA6B7)]
                texel.rightShell = [Color(hex: 0x885CE7), Color(hex: 0x6653BC)]
                variants = [gray, texel]
            case .wiiu:
                // The white GamePad: matte white plastic, white caps and sticks with grey lettering.
                var white = original
                white.id = "matte-white"
                white.name = "Matte White"
                white.shell = [Color(hex: 0xF5F6F8), Color(hex: 0xDADCE1)]
                white.dpad = Color(hex: 0xEEEFF2); white.face = Color(hex: 0xF3F4F6); white.faceText = Color(hex: 0x8A8F99)
                white.key = Color(hex: 0xF3F4F6); white.keyText = Color(hex: 0x8A8F99); white.label = Color(hex: 0x8A8F99)
                white.stick = Color(hex: 0xF4F5F7)
                variants = [white]
            default: break
            }
            // The plain themed pads stay on the systems that offered them before.
            let keepsLegacy: Set<GameSystem> = [.nes, .snes, .gamecube, .psp, .nds, .n3ds, .wiiu]
            return [original] + variants + solid + crystal.map { finish($0, clear: true) }
                + (keepsLegacy.contains(system) ? legacy.map { themed($0, on: original, system: system) } : [])
        }
    }
}

/// Which buttons a system's controller has and how they are arranged.
struct PadSpec {
    struct Face: Identifiable {
        let label: String
        /// The core button this presses. Nil for controls the cores can't take yet.
        let pad: RetroPad?
        /// Offset from the centre of the face-button cluster.
        let x: CGFloat
        let y: CGFloat
        var size: CGFloat = 54
        var color: Color?
        var text: Color?
        /// An SF Symbol drawn instead of the label.
        var symbol: String?
        var id: String { label }
    }

    struct Key: Identifiable {
        let label: String
        let pad: RetroPad?
        var id: String { label }
        /// The Wii U skin's key that swaps the TV and GamePad pictures.
        static let swapScreens = "Swap"
    }

    var faces: [Face]
    var leftShoulders: [Key] = []
    var rightShoulders: [Key] = []
    var keys: [Key]
    var leftStick = false
    var rightStick = false
    var rightStickColor: Color?

    private static func diamond(
        top: (String, RetroPad?), right: (String, RetroPad?), bottom: (String, RetroPad?), left: (String, RetroPad?),
        size: CGFloat = 52, spread: CGFloat = 50, colors: [Color?] = [nil, nil, nil, nil], text: [Color?] = [nil, nil, nil, nil],
        symbols: [String?] = [nil, nil, nil, nil]
    ) -> [Face] {
        [
            Face(label: top.0, pad: top.1, x: 0, y: -spread, size: size, color: colors[0], text: text[0], symbol: symbols[0]),
            Face(label: right.0, pad: right.1, x: spread, y: 0, size: size, color: colors[1], text: text[1], symbol: symbols[1]),
            Face(label: bottom.0, pad: bottom.1, x: 0, y: spread, size: size, color: colors[2], text: text[2], symbol: symbols[2]),
            Face(label: left.0, pad: left.1, x: -spread, y: 0, size: size, color: colors[3], text: text[3], symbol: symbols[3]),
        ]
    }

    /// Triangle, circle, cross and square, in the colours those buttons have always had.
    private static var shapes: [Face] {
        diamond(
            top: ("Triangle", .x), right: ("Circle", .a), bottom: ("Cross", .b), left: ("Square", .y),
            text: [Color(hex: 0x39C29A), Color(hex: 0xE5604F), Color(hex: 0x6C97EE), Color(hex: 0xE08FC9)],
            symbols: ["triangle", "circle", "xmark", "square"])
    }

    private static let selectStart = [Key(label: "Select", pad: .select), Key(label: "Start", pad: .start)]

    /// The Wii's other two controllers, with the core buttons Dolphin reads for each (see its libretro Input.cpp).
    private static func wiiSpec(_ controller: WiiController) -> PadSpec {
        let minusPlus = [Key(label: "−", pad: .select), Key(label: "+", pad: .start)]
        switch controller {
        case .sideways:
            // Held like an NES pad: 1 and 2 under the right thumb with A and B beside them, as in ZETA. The stick tilts
            // the Remote (steering in Mario Kart Wii).
            return PadSpec(
                faces: [
                    Face(label: "1", pad: .b, x: 0, y: -54, size: 56), Face(label: "2", pad: .a, x: -54, y: 0, size: 56),
                    Face(label: "A", pad: .x, x: 54, y: 0, size: 56), Face(label: "B", pad: .y, x: 0, y: 54, size: 56),
                ],
                leftShoulders: [Key(label: "Shake", pad: .r2)], keys: minusPlus, leftStick: true)
        case .classic:
            // Dolphin reads L and R from the analog triggers and ZL and ZR from the shoulder buttons.
            return PadSpec(
                faces: diamond(top: ("x", .x), right: ("a", .a), bottom: ("b", .b), left: ("y", .y), size: 44, spread: 44),
                leftShoulders: [Key(label: "L", pad: .l2), Key(label: "ZL", pad: .l)],
                rightShoulders: [Key(label: "ZR", pad: .r), Key(label: "R", pad: .r2)],
                keys: minusPlus, leftStick: true, rightStick: true)
        case .nunchuk:
            return spec(for: .wii)
        }
    }
    private static let lr = ([Key(label: "L", pad: .l)], [Key(label: "R", pad: .r)])

    static func spec(for system: GameSystem, wii: WiiController = .nunchuk) -> PadSpec {
        if system == .wii && wii != .nunchuk { return wiiSpec(wii) }
        switch system {
        case .nes, .gb, .gbc:
            return PadSpec(
                faces: [Face(label: "B", pad: .b, x: -40, y: 26, size: 64), Face(label: "A", pad: .a, x: 40, y: -26, size: 64)],
                keys: selectStart)
        case .gba:
            return PadSpec(
                faces: [Face(label: "B", pad: .b, x: -40, y: 26, size: 64), Face(label: "A", pad: .a, x: 40, y: -26, size: 64)],
                leftShoulders: lr.0, rightShoulders: lr.1, keys: selectStart)
        case .snes:
            let dark = Color(hex: 0x4A2E9E), light = Color(hex: 0xC4BAEE)
            return PadSpec(
                faces: diamond(
                    top: ("X", .x), right: ("A", .a), bottom: ("B", .b), left: ("Y", .y),
                    colors: [light, dark, dark, light], text: [dark, .white, .white, dark]),
                leftShoulders: lr.0, rightShoulders: lr.1, keys: selectStart)
        case .genesis:
            return PadSpec(
                faces: [
                    Face(label: "A", pad: .y, x: -58, y: 24, size: 56), Face(label: "B", pad: .b, x: 0, y: -8, size: 56),
                    Face(label: "C", pad: .a, x: 58, y: -20, size: 56),
                ],
                keys: [Key(label: "Start", pad: .start)])
        case .n64:
            let yellow = Color(hex: 0xF2C230), ink = Color(hex: 0x4A3B00)
            return PadSpec(
                faces: [
                    Face(label: "A", pad: .b, x: -30, y: 46, size: 56, color: Color(hex: 0x1C5FD6)),
                    Face(label: "B", pad: .y, x: -66, y: 2, size: 50, color: Color(hex: 0x1E9E4A)),
                    Face(label: "C up", pad: .x, x: 44, y: -62, size: 36, color: yellow, text: ink, symbol: "arrowtriangle.up.fill"),
                    Face(label: "C left", pad: .l, x: 12, y: -30, size: 36, color: yellow, text: ink, symbol: "arrowtriangle.left.fill"),
                    Face(label: "C right", pad: .r, x: 76, y: -30, size: 36, color: yellow, text: ink, symbol: "arrowtriangle.right.fill"),
                    Face(label: "C down", pad: .a, x: 44, y: 2, size: 36, color: yellow, text: ink, symbol: "arrowtriangle.down.fill"),
                ],
                leftShoulders: [Key(label: "L", pad: .select), Key(label: "Z", pad: .l2)], rightShoulders: [Key(label: "R", pad: .r2)],
                keys: [Key(label: "Start", pad: .start)], leftStick: true)
        case .dreamcast:
            return PadSpec(faces: diamond(top: ("Y", .x), right: ("B", .a), bottom: ("A", .b), left: ("X", .y)),
                           leftShoulders: [Key(label: "L", pad: .l2)], rightShoulders: [Key(label: "R", pad: .r2)],
                           keys: [Key(label: "Start", pad: .start)], leftStick: true)
        case .ps1:
            return PadSpec(
                faces: shapes,
                leftShoulders: [Key(label: "L1", pad: .l), Key(label: "L2", pad: .l2)],
                rightShoulders: [Key(label: "R2", pad: .r2), Key(label: "R1", pad: .r)], keys: selectStart,
                leftStick: true, rightStick: true)
        case .ps2:
            return PadSpec(
                faces: shapes,
                leftShoulders: [Key(label: "L1", pad: .l), Key(label: "L2", pad: .l2)],
                rightShoulders: [Key(label: "R2", pad: .r2), Key(label: "R1", pad: .r)], keys: selectStart,
                leftStick: true, rightStick: true)
        case .psp:
            return PadSpec(faces: shapes, leftShoulders: lr.0, rightShoulders: lr.1, keys: selectStart, leftStick: true)
        case .vita:
            return PadSpec(faces: shapes, leftShoulders: lr.0, rightShoulders: lr.1, keys: selectStart, leftStick: true, rightStick: true)
        case .gamecube:
            let grey = Color(hex: 0xC9CBD3), ink = Color(hex: 0x3E3496)
            return PadSpec(
                faces: [
                    Face(label: "A", pad: .a, x: 4, y: 12, size: 74, color: Color(hex: 0x19A974)),
                    Face(label: "B", pad: .b, x: -56, y: 48, size: 44, color: Color(hex: 0xD7373F)),
                    Face(label: "X", pad: .x, x: 66, y: 2, size: 44, color: grey, text: ink),
                    Face(label: "Y", pad: .y, x: -6, y: -54, size: 44, color: grey, text: ink),
                ],
                // The core reads L and R from the trigger pair and Z from the right shoulder.
                leftShoulders: [Key(label: "L", pad: .l2)], rightShoulders: [Key(label: "Z", pad: .r), Key(label: "R", pad: .r2)],
                keys: [Key(label: "Start", pad: .start)], leftStick: true, rightStick: true, rightStickColor: Color(hex: 0xF2C230))
        case .nds:
            return PadSpec(
                faces: diamond(top: ("X", .x), right: ("A", .a), bottom: ("B", .b), left: ("Y", .y), size: 46, spread: 44),
                leftShoulders: lr.0, rightShoulders: lr.1, keys: selectStart)
        case .n3ds:
            // The New 3DS adds ZL and ZR inboard of L and R (the core reads them as L2 and R2).
            return PadSpec(
                faces: diamond(top: ("X", .x), right: ("A", .a), bottom: ("B", .b), left: ("Y", .y), size: 46, spread: 44),
                leftShoulders: [Key(label: "L", pad: .l), Key(label: "ZL", pad: .l2)],
                rightShoulders: [Key(label: "ZR", pad: .r2), Key(label: "R", pad: .r)], keys: selectStart, leftStick: true)
        case .wii:
            return PadSpec(
                // The Remote and Nunchuk together, as the core maps them: the stick is the Nunchuk's, C and Z
                // are its two buttons, and Shake is a flick of the Remote (the spin in Super Mario Galaxy).
                faces: [
                    Face(label: "A", pad: .a, x: 30, y: -6, size: 66), Face(label: "B", pad: .b, x: -38, y: 44, size: 50),
                    Face(label: "C", pad: .x, x: -44, y: -40, size: 42), Face(label: "Z", pad: .y, x: 34, y: 62, size: 42),
                ],
                // Nothing sits top right, where Texel's menu button is.
                leftShoulders: [Key(label: "Shake", pad: .r2)],
                keys: [Key(label: "−", pad: .l), Key(label: "1", pad: .start), Key(label: "2", pad: .select), Key(label: "+", pad: .r)],
                leftStick: true, rightStick: true)
        case .wiiu, .nintendoSwitch:
            return PadSpec(
                faces: diamond(top: ("X", .x), right: ("A", .a), bottom: ("B", .b), left: ("Y", .y), size: 44, spread: 42),
                leftShoulders: [Key(label: "L", pad: .l), Key(label: "ZL", pad: .l2)],
                rightShoulders: [Key(label: "ZR", pad: .r2), Key(label: "R", pad: .r)],
                // The GamePad's stick clicks, and a key that swaps the TV and GamePad pictures (no console button: the
                // skin hands it to the player).
                keys: [Key(label: "−", pad: .select), Key(label: "+", pad: .start)]
                    + (system == .wiiu ? [Key(label: "L3", pad: .l3), Key(label: "R3", pad: .r3), Key(label: PadSpec.Key.swapScreens, pad: nil)] : []),
                leftStick: true, rightStick: true)
        }
    }
}

/// The built-in on-screen controller: a system's buttons (`PadSpec`) drawn in a `PadStyle`.
struct SkinnedPad: View {
    let input: GameInput
    let style: PadStyle
    let system: GameSystem
    /// Landscape: buttons sit over the picture, so the shell is left out.
    let compact: Bool
    /// Where the player moved each part, and the editor while they are rearranging.
    var layout = TouchLayout()
    var editor: PadLayoutEditor?

    private func movable(_ group: PadGroup) -> MovablePadGroup {
        MovablePadGroup(group: group, layout: layout, landscape: compact, editor: editor)
    }

    private var spec: PadSpec { PadSpec.spec(for: system, wii: input.wiiController) }
    private var showsShell: Bool { style.shell != nil && !compact }
    private var hasSticks: Bool { spec.leftStick || spec.rightStick }
    /// Consoles with two sticks put the left stick first and the d-pad below it.
    private var stickFirst: Bool { spec.leftStick && spec.rightStick }

    var body: some View {
        VStack(spacing: compact ? 6 : 12) {
            if !spec.leftShoulders.isEmpty || !spec.rightShoulders.isEmpty {
                HStack(spacing: 8) {
                    HStack(spacing: 8) { ForEach(spec.leftShoulders) { pill($0, width: spec.leftShoulders.count > 1 ? 58 : 80) } }
                        .modifier(movable(.leftShoulders))
                    Spacer()
                    HStack(spacing: 8) { ForEach(spec.rightShoulders) { pill($0, width: spec.rightShoulders.count > 1 ? 58 : 80) } }
                        // In landscape the game menu button sits in the top-right corner.
                        .padding(.trailing, compact ? 50 : 0)
                        .modifier(movable(.rightShoulders))
                }
            }
            if compact { Spacer(minLength: 0) }
            HStack(alignment: .center) {
                if stickFirst {
                    // Twin-stick consoles: games move with the left stick, so it gets the thumb's resting place.
                    SkinStick(input: input, index: 0, color: style.stick, size: 128).frame(width: 136, height: 136).modifier(movable(.leftStick))
                } else {
                    SkinDPad(input: input, color: style.dpad).frame(width: 136, height: 136).modifier(movable(.dpad))
                }
                Spacer(minLength: 0)
                ZStack {
                    ForEach(spec.faces) { face in
                        faceButton(face).offset(x: face.x, y: face.y)
                    }
                }
                .frame(width: 176, height: 176)
                .modifier(movable(.faces))
            }
            HStack(spacing: style.slantedKeys ? 22 : 12) {
                if stickFirst {
                    SkinDPad(input: input, color: style.dpad).frame(width: 92, height: 92).modifier(movable(.dpad))
                } else if hasSticks {
                    stick(visible: spec.leftStick, color: style.stick).modifier(movable(.leftStick))
                }
                Spacer(minLength: 0)
                Group {
                    if stickFirst && !compact {
                        // Portrait twin-stick pads: d-pad, Select/Start and the right stick share one row, which only
                        // fits a phone's width with the two keys stacked.
                        VStack(spacing: 8) { ForEach(spec.keys) { small($0) } }
                    } else {
                        HStack(spacing: style.slantedKeys ? 22 : 12) { ForEach(spec.keys) { small($0) } }
                    }
                }
                .modifier(movable(.keys))
                Spacer(minLength: 0)
                if hasSticks {
                    SkinStick(input: input, index: 1, color: style.usesButtonColors ? (spec.rightStickColor ?? style.stick) : style.stick,
                              size: stickFirst ? 92 : 62)
                        .opacity(spec.rightStick ? 1 : 0).allowsHitTesting(spec.rightStick)
                        .modifier(movable(.rightStick))
                }
            }
            if !compact { Spacer(minLength: 0) }
        }
        .padding(showsShell ? 18 : 0)
        .background {
            if showsShell, let colors = style.shell {
                let shape = UnevenRoundedRectangle(
                    topLeadingRadius: style.shellCorner, bottomLeadingRadius: style.shellCorner,
                    bottomTrailingRadius: system == .gb && style.usesButtonColors ? 78 : style.shellCorner,
                    topTrailingRadius: style.shellCorner, style: .continuous)
                shape.fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                    .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.5), radius: 14, y: 8)
            }
        }
        .opacity(compact && style.shell != nil ? 0.82 : 1)
    }

    private func faceButton(_ face: PadSpec.Face) -> some View {
        let fill = style.usesButtonColors ? (face.color ?? style.face) : style.face
        let ink = style.usesButtonColors ? (face.text ?? style.faceText) : style.faceText
        return hold(face.pad, name: face.label) { pressed in
            VStack(spacing: 3) {
                ZStack {
                    if style.gradientFaces {
                        Circle().fill(Theme.brand)
                    } else {
                        Circle().fill(fill)
                    }
                    // A soft highlight so the button reads as raised.
                    Circle().fill(RadialGradient(
                        colors: [.white.opacity(0.32), .clear], center: .init(x: 0.32, y: 0.26), startRadius: 0, endRadius: face.size * 0.6))
                    if let symbol = face.symbol {
                        Image(systemName: symbol).font(.system(size: face.size * 0.4, weight: .bold)).foregroundStyle(ink)
                    } else if !style.labelsOutside {
                        Text(face.label).font(Theme.display(face.size * 0.36)).foregroundStyle(ink)
                    }
                }
                .frame(width: face.size, height: face.size)
                .shadow(color: .black.opacity(0.35), radius: pressed ? 1 : 5, y: pressed ? 1 : 4)
                .scaleEffect(pressed ? 0.93 : 1)
                .brightness(pressed ? -0.12 : 0)
                if style.labelsOutside && face.symbol == nil {
                    Text(face.label).font(Theme.display(13)).foregroundStyle(compact ? .white : style.label)
                }
            }
        }
    }

    private func pill(_ key: PadSpec.Key, width: CGFloat) -> some View {
        hold(key.pad, name: key.label) { pressed in
            Text(key.label)
                .font(Theme.mono(13, weight: .bold))
                .foregroundStyle(style.keyText)
                .frame(width: width, height: 36)
                .background(style.key, in: Capsule())
                .shadow(color: .black.opacity(0.3), radius: pressed ? 0 : 3, y: pressed ? 0 : 2)
                .brightness(pressed ? -0.15 : 0)
        }
    }

    @ViewBuilder
    private func small(_ key: PadSpec.Key) -> some View {
        if style.slantedKeys {
            hold(key.pad, name: key.label) { pressed in
                VStack(spacing: 8) {
                    Capsule().fill(style.key)
                        .frame(width: 56, height: 17)
                        .rotationEffect(.degrees(-25))
                        .shadow(color: .black.opacity(0.3), radius: pressed ? 0 : 2, y: pressed ? 0 : 2)
                        .brightness(pressed ? -0.15 : 0)
                    Text(key.label.uppercased()).font(Theme.mono(9, weight: .bold)).foregroundStyle(compact ? .white : style.label)
                }
                .frame(width: 66, height: 48)
            }
        } else {
            pill(key, width: key.label.count <= 1 ? 48 : 78)
        }
    }

    /// An analog stick. Index 0 is the left stick, 1 the right.
    @ViewBuilder
    private func stick(visible: Bool, color: Color, index: Int = 0) -> some View {
        if visible {
            SkinStick(input: input, index: index, color: color)
        } else {
            Color.clear.frame(width: 62, height: 62).accessibilityHidden(true)
        }
    }

    /// A button the core understands holds while touched; one it doesn't is drawn but does nothing.
    @ViewBuilder
    private func hold<Label: View>(_ pad: RetroPad?, name: String, @ViewBuilder label: @escaping (Bool) -> Label) -> some View {
        if let pad {
            PadButton(input: input, button: pad, label: label)
        } else {
            label(false).accessibilityLabel("\(name), not available yet")
        }
    }
}

/// The finger positions the stick inside a circular gate. Only the cap coasts on release.
/// A drag walks immediately. Holding the center before dragging temporarily turns
/// the same touch into a Nunchuk swing, leaving the other thumb free for the Remote.
struct WiiNunchukStickContact {
    private var centerDeadline: TimeInterval?
    private(set) var swinging = false

    mutating func move(first: Bool, radius: CGFloat, time: TimeInterval) {
        if first {
            swinging = false
            centerDeadline = radius <= 0.3 ? time + 0.35 : nil
        } else if let deadline = centerDeadline {
            if time >= deadline { swinging = true; centerDeadline = nil }
            else if radius > 0.3 { centerDeadline = nil }
        }
    }
}

/// The light ring of an RGB finish round a stick, live: the rainbow turns once every few seconds and breathes softly.
/// Drawn past its frame, never touched; still when Reduce Motion is on.
struct RGBStickLights: View {
    /// The player's choice to light the sticks on RGB finishes (on unless turned off in the touch-control settings).
    static let preference = "skins.stickLights"
    /// The stick's diameter on screen.
    let size: CGFloat
    /// Where in the cycle this ring starts, so two sticks don't move in step.
    var offset: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let period: Double = 6

    var body: some View {
        let bleed = size * 0.4
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let phase = reduceMotion ? offset : (t / Self.period + offset).truncatingRemainder(dividingBy: 1)
            Canvas { ctx, _ in
                ConsoleControlArtwork.rgbRing(around: CGRect(x: bleed, y: bleed, width: size, height: size), phase: phase, ctx)
            }
        }
        .frame(width: size + bleed * 2, height: size + bleed * 2)
        .padding(-bleed)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// On the full-screen overlay: a small round button in the middle of the d-pad (left stick) or of the face buttons
/// (right stick). Press and hold it and it works as that analogue stick: the stick's ring opens round the finger, a drag
/// tilts it, letting go centres it.
struct SkinStickNub: View {
    let input: GameInput
    let index: Int
    /// The button's diameter on screen.
    let size: CGFloat
    var tint: Color?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGSize = .zero
    @State private var held = false
    @State private var atRim = false
    /// The ring that opens while held, and how far the thumb travels in it (as on the overlay's own sticks).
    private var gate: CGFloat { size * 3.6 }
    private var travel: CGFloat { gate * 0.245 }

    var body: some View {
        Color.clear
            .frame(width: size, height: size)
            .overlay {
                Canvas { ctx, canvas in
                    let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
                    if held {
                        let ring = CGRect(x: center.x - gate / 2, y: center.y - gate / 2, width: gate, height: gate)
                        ConsoleControlArtwork.stick(in: ring, color: .white, system: nil, offset: offset, held: true, outline: true, tint: tint, ctx)
                    } else {
                        ConsoleControlArtwork.stickNub(in: CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size), tint: tint, ctx)
                    }
                }
                // Room for the thumb pushed to the edge of its travel (it reaches past the ring) and its glow.
                .frame(width: gate * 1.5, height: gate * 1.5)
                .allowsHitTesting(false)
            }
            .overlay {
                PadContact { point, bounds in
                    let dx = point.x - bounds.width / 2, dy = point.y - bounds.height / 2
                    let radius = hypot(dx, dy) / travel
                    let limit = max(1, radius)
                    if !held { held = true; PadHaptics.stickEngaged() }
                    if !atRim && radius >= 0.96 {
                        atRim = true
                        PadHaptics.rim()
                    } else if radius < 0.76 { atRim = false }
                    offset = CGSize(width: dx / limit, height: dy / limit)
                    input.setTouchStick(index, x: Float(offset.width / travel), y: Float(offset.height / travel))
                } finish: { cancelled in
                    input.setTouchStick(index, x: 0, y: 0)
                    if !cancelled { PadHaptics.recenter(distance: hypot(offset.width, offset.height) / travel) }
                    atRim = false
                    withAnimation(reduceMotion || cancelled ? nil : .spring(response: 0.26, dampingFraction: 0.66)) { offset = .zero }
                    held = false
                }
            }
            .accessibilityElement()
            .accessibilityLabel(index == 0 ? "Left stick button" : "Right stick button")
            .accessibilityHint("Touch and hold, then drag to move the stick.")
    }
}

struct SkinStick: View {
    let input: GameInput
    let index: Int
    let color: Color
    var size: CGFloat = 62
    var invisible = false
    var hardwareSystem: GameSystem?
    var outline = false
    var tint: Color?
    var artwork: UIImage?
    var artworkSize: CGSize?
    var hitSize: CGSize?
    var restOffset: CGSize = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGSize = .zero
    @State private var held = false
    @State private var atRim = false
    @State private var nunchukContact = WiiNunchukStickContact()
    private var travel: CGFloat { max(1, size * 0.245) }

    var body: some View {
        ZStack {
            if let artwork, let artworkSize {
                Image(uiImage: artwork).resizable().frame(width: artworkSize.width, height: artworkSize.height).offset(offset)
            } else {
                StickCap(color: invisible ? .white.opacity(0.65) : color, system: hardwareSystem, offset: offset, held: held, outline: outline, tint: tint)
                    .opacity(invisible && !held ? 0 : 1)
                    .frame(width: size, height: size)
            }
        }
            .offset(restOffset)
            .frame(width: hitSize?.width ?? size, height: hitSize?.height ?? size)
            .overlay {
                PadContact { point, bounds in
                    let dx = point.x - bounds.width / 2 - restOffset.width, dy = point.y - bounds.height / 2 - restOffset.height
                    let radius = hypot(dx, dy) / travel
                    let limit = max(1, radius)
                    if index == 0, input.system == .wii, input.sticksSwing {
                        let wasSwinging = nunchukContact.swinging
                        nunchukContact.move(first: !held, radius: radius, time: ProcessInfo.processInfo.systemUptime)
                        if nunchukContact.swinging && !wasSwinging {
                            input.setTouch(.l3, pressed: true)
                            PadHaptics.stickEngaged()
                        }
                    }
                    if !held { held = true; PadHaptics.stickEngaged() }
                    if !atRim && radius >= 0.96 {
                        atRim = true
                        PadHaptics.rim()
                    } else if radius < 0.76 { atRim = false }
                    offset = CGSize(width: dx / limit, height: dy / limit)
                    input.setTouchStick(index, x: Float(offset.width / travel), y: Float(offset.height / travel))
                } finish: { cancelled in
                    input.setTouchStick(index, x: 0, y: 0)
                    if nunchukContact.swinging { input.setTouch(.l3, pressed: false) }
                    nunchukContact = WiiNunchukStickContact()
                    if !cancelled { PadHaptics.recenter(distance: hypot(offset.width, offset.height) / travel) }
                    held = false
                    atRim = false
                    withAnimation(reduceMotion || cancelled ? nil : .spring(response: 0.26, dampingFraction: 0.66)) { offset = .zero }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(index == 0 ? "Left stick" : "Right stick")
    }
}

private struct StickCap: View, Animatable {
    let color: Color
    let system: GameSystem?
    var offset: CGSize
    let held: Bool
    let outline: Bool
    var tint: Color?
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(offset.width, offset.height) }
        set { offset = CGSize(width: newValue.first, height: newValue.second) }
    }
    /// Room round the stick for its cap, ring and shadow when it is pushed towards an edge (the Joy-Con's cap
    /// overhangs its opening): drawn, never touched.
    private static let bleed: CGFloat = 16

    var body: some View {
        let bleed = Self.bleed
        Canvas { ctx, size in
            let rect = CGRect(x: bleed, y: bleed, width: size.width - bleed * 2, height: size.height - bleed * 2)
            ConsoleControlArtwork.stick(in: rect, color: color, system: system, offset: offset, held: held, outline: outline, tint: tint, ctx)
        }
        .padding(-bleed)
        .allowsHitTesting(false)
    }
}

/// A socket stays in place while its cap follows touch-down, release or cancellation.
struct PadButton<Label: View>: View {
    let input: GameInput
    let button: RetroPad
    var name: String?
    @ViewBuilder let label: (Bool) -> Label
    @State private var pressed = false

    var body: some View {
        label(pressed)
            .overlay {
                PadContact { _, _ in
                    guard !pressed else { return }
                    pressed = true
                    input.setTouch(button, pressed: true)
                    PadHaptics.press()
                } finish: { cancelled in
                    pressed = false
                    input.setTouch(button, pressed: false)
                    if !cancelled { PadHaptics.release() }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name ?? "\(String(describing: button)) button")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                input.setTouch(button, pressed: true)
                PadHaptics.press()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { if !pressed { input.setTouch(button, pressed: false) } }
            }
    }
}

/// Presses one or more buttons simultaneously while held (for overlay extra and combo buttons).
struct PadComboButton<Label: View>: View {
    let input: GameInput
    let buttons: [RetroPad]
    let name: String
    @ViewBuilder let label: (Bool) -> Label
    @State private var pressed = false

    var body: some View {
        label(pressed)
            .overlay {
                PadContact { _, _ in
                    guard !pressed else { return }
                    pressed = true
                    for button in buttons { input.setTouch(button, pressed: true) }
                    PadHaptics.press()
                } finish: { cancelled in
                    pressed = false
                    for button in buttons { input.setTouch(button, pressed: false) }
                    if !cancelled { PadHaptics.release() }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                for button in buttons { input.setTouch(button, pressed: true) }
                PadHaptics.press()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    if !pressed { for button in buttons { input.setTouch(button, pressed: false) } }
                }
            }
    }
}

/// The same eight-way gate drives the game's direction bits and the visible rocker.
struct SkinDPad: View {
    let input: GameInput
    var color: Color = .white.opacity(0.18)
    var invisible = false
    var segmented = false
    var outline = false
    var well = true
    var crystal = false
    /// The Genesis pad: a round rocker set in a ring with printed arrows.
    var disc = false
    /// Arrows moulded into the cross in its own plastic (the Game Boy Color).
    var engraved = false
    /// The NES cross in its pale cross-shaped frame.
    var framed = false
    /// The Game Boy cross: grip ridges instead of arrows.
    var ridged = false
    /// The DS Lite cross: a dark outline and a groove along each arm.
    var lined = false
    /// The Wii Remote's cross: rounder arm ends and a thinner outline.
    var rounded = false
    /// The 3DS cross: short pale lines on the arms instead of dark grooves.
    var paleLines = false
    /// The GameCube cross: outlined arrows and a dark slot round it, in a shallow hollow of the shell's colour.
    var cube = false
    /// The PSP's keys: thin outlined arrows.
    var hollowArrows = false
    /// The left Joy-Con's four separate round direction buttons.
    var joyCon = false
    /// Tinted glass, for the full-screen overlay.
    var tint: Color?
    /// The shell's colour on clear shells, for parts moulded in it (the Genesis ring).
    var housing: Color?
    var authoredFrame: CGRect?
    @State private var bits: UInt32 = 0

    /// Room round the cross for shadows and the Joy-Con's round buttons, which reach the frame's edge: drawn, never
    /// touched.
    private static let bleed: CGFloat = 14

    var body: some View {
        let bleed = Self.bleed
        Canvas { ctx, size in
            if !invisible || bits != 0 {
                let own = CGRect(x: bleed, y: bleed, width: size.width - bleed * 2, height: size.height - bleed * 2)
                ConsoleControlArtwork.dpad(in: authoredFrame?.offsetBy(dx: bleed, dy: bleed) ?? own,
                                          color: invisible ? .white.opacity(0.22) : color, bits: bits, segmented: segmented, outline: outline, well: well,
                                          crystal: crystal && !outline, disc: disc && !outline, engraved: engraved && !outline,
                                          framed: framed && !outline, ridged: ridged && !outline, lined: lined && !outline, rounded: rounded && !outline, paleLines: paleLines, cube: cube && !outline, hollowArrows: hollowArrows, joyCon: joyCon && !outline, housing: outline ? nil : housing, tint: outline ? tint : nil, ctx)
            }
        }
        .padding(-bleed)
        .allowsHitTesting(false)
        .overlay {
            PadContact { point, size in
                let r = authoredFrame ?? CGRect(origin: .zero, size: size)
                let dx = point.x - r.midX, dy = point.y - r.midY
                let dead = min(r.width, r.height) * 0.14
                var next: UInt32 = 0
                if dx < -dead { next |= RetroPad.left.bit }
                if dx > dead { next |= RetroPad.right.bit }
                if dy < -dead { next |= RetroPad.up.bit }
                if dy > dead { next |= RetroPad.down.bit }
                if next != bits, next != 0 { PadHaptics.direction() }
                apply(next)
            } finish: { cancelled in
                if bits != 0 && !cancelled { PadHaptics.release() }
                apply(0)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Direction pad")
    }

    private func apply(_ next: UInt32) {
        guard bits != next else { return }
        let directions = RetroPad.up.bit | RetroPad.down.bit | RetroPad.left.bit | RetroPad.right.bit
        input.touchBits = (input.touchBits & ~directions) | next
        bits = next
    }
}
