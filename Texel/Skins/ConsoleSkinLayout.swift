import SwiftUI

/// Artwork, hit regions and the game viewport all use the same unscaled coordinates.
struct ConsoleSkinLayout {
    /// `pad`: the game fills the top of a squarer portrait screen (the open iPhone Duo, an iPad) and the controller
    /// sits below it, as a pad. `keyboard`: the DS touch screen and its controls in a wide strip shown like a
    /// keyboard along the bottom of the whole screen, while the app itself shows the top screen in Split View.
    enum Presentation { case portrait, landscape, controls, pad, keyboard }

    /// Systems whose portrait skin becomes a controller under the picture on squarer screens.
    static let padSystems: Set<GameSystem> = [.nes, .snes, .n64, .gba, .gbc, .genesis]
    static let padSize = CGSize(width: 640, height: 300)
    static let keyboardSize = CGSize(width: 900, height: 300)

    /// Whether a portrait screen of this size is square enough to show the game above a controller.
    static func usesPad(_ system: GameSystem, in size: CGSize) -> Bool {
        padSystems.contains(system) && size.width > 0 && size.height > size.width && size.height / size.width < 1.62
    }
    enum Part {
        case dpad, stick(Int), face(PadSpec.Face), key(PadSpec.Key), menu
        /// On the full-screen overlay: a small round button in the middle of the d-pad (left stick) or of the face
        /// buttons (right stick). Pressed and held, it works as that analogue stick.
        case nub(Int)
    }

    struct Control: Identifiable {
        let part: Part
        let group: PadGroup?
        let frame: CGRect
        /// The housing outline a part tucks behind, in layout coordinates (the GBA's shoulder rockers).
        var housing: Path?
        var id: String {
            switch part {
            case .dpad: "Direction pad"
            case .stick(let i): i == 0 ? "Left stick" : "Right stick"
            case .face(let face): face.label
            case .key(let key): key.label
            case .menu: "Game menu"
            case .nub(let i): i == 0 ? "Left stick button" : "Right stick button"
            }
        }
    }

    let system: GameSystem
    /// For the Wii: which controller the pad stands for.
    let wiiController: WiiController
    let presentation: Presentation
    let size: CGSize
    let deck: CGRect
    let window: CGRect?
    /// For two-screen systems, where each screen lands inside `window`. Everything else in the window is shell.
    let screens: [CGRect]
    let stamp: CGPoint
    var controls: [Control]
    /// The controls float over a full-screen picture instead of sitting on a housing.
    let overlay: Bool
    /// How far the housing was stretched vertically to fill the screen it is on (1 = the designed proportions).
    let vScale: CGFloat
    /// How far the shell continues past the layout to reach the edges of the physical screen (under the status bar,
    /// the home indicator and any margin left by scaling), in layout units. Only the housing is drawn there.
    var bleed: EdgeInsets?
    /// The shortcuts shown in the bezel under the picture, and where that strip is.
    let quickActions: [QuickAction]
    let quickBar: CGRect?
    /// Shortcuts placed one by one instead of in a strip: the 3DS in portrait keeps them in the dark beside the top
    /// of the touch screen, two on each side, as ZETA does.
    var sideQuickSlots: [CGRect] = []
    /// The shortcut strip sits on the shell itself (above the 3DS's screens in landscape) rather than in the bezel.
    var quickBarOnShell = false
    /// The 3DS in portrait: the dark bezel runs the full width beside the touch screen, as in ZETA, so the shortcuts and
    /// the L and R tabs sit on black.
    var fullWidthBezel = false
    /// Where clear shells print the name instead of `stamp`, where their see-through insides leave more room (the Wii U in
    /// landscape: low, left of HOME).
    var clearStamp: CGPoint?
    /// The Switch's Capture button, moulded on the left Joy-Con (shown, not pressable: Texel has its own shortcuts).
    var captureSpot: CGPoint?
    /// The Switch in handheld mode: where the black tablet runs between the two Joy-Con in landscape.
    static let switchTablet: ClosedRange<CGFloat> = 150...690
    var wide: Bool { presentation == .landscape }
    /// The landscape Game Boy Advance housing is taller than the others, for its shoulder rockers.
    static let advanceSize = CGSize(width: 840, height: 404)
    /// The housing sits 20 points down inside the layout, leaving room for the rockers above its top edge.
    static func advanceHousingRect(height: CGFloat) -> CGRect { CGRect(x: 3, y: 24, width: 834, height: height - 28) }
    var folding: Bool { [.gba, .nds, .n3ds].contains(system) && (presentation == .portrait || presentation == .controls) && !openDS }
    /// The DS opened flat on a squarer screen: top screen, hinge, then the touch screen among the controls.
    let openDS: Bool
    /// Where the hinge runs across an open DS, in layout coordinates.
    let openHinge: CGFloat?

    /// Whether a screen of this size is square enough to show the DS opened flat, in either orientation.
    static func opensDS(_ system: GameSystem, in size: CGSize) -> Bool {
        guard system == .nds, size.width > 0, size.height > 0 else { return false }
        return max(size.width, size.height) / min(size.width, size.height) < 1.62
    }

    /// `fill` is the space the housing will be shown in: the housing grows taller to fill it, spacing its parts out.
    init(system: GameSystem, presentation: Presentation, displayAspect: CGFloat? = nil, dsTouchScreenOnly: Bool = false,
         overlayControls: Bool = false, fill: CGSize? = nil,
         quickActions: [QuickAction] = [], wii: WiiController = .nunchuk) {
        self.system = system
        wiiController = system == .wii ? wii : .nunchuk
        // The strip of shortcuts needs a bezel under the picture: not over a full-screen picture or on the DS strip.
        let actions = overlayControls || presentation == .controls || presentation == .keyboard ? [] : quickActions
        self.quickActions = actions
        // Over a pad (the open Duo held upright) there is room for a taller strip with bigger shortcuts.
        let strip: CGFloat = actions.isEmpty ? 0 : (presentation == .pad ? 48 : 26)
        // The 3DS in portrait puts its shortcuts and L and R beside the touch screen, so the screens keep the strip's
        // height.
        let sideShortcuts = system == .n3ds && presentation == .portrait && !overlayControls
            && !(fill.map { Self.opensDS(system, in: $0) } ?? false)
        self.presentation = presentation
        overlay = overlayControls
        let wide = presentation == .landscape
        let wideAdvance = wide && system == .gba && !overlayControls
        let wideDS = wide && (system == .nds || system == .n3ds) && !overlayControls
        let baseTop: CGFloat = switch system {
        case .gb, .gbc: 366
        case .gba: 310
        case .nds, .n3ds: 462
        case .psp, .vita, .wiiu, .nintendoSwitch: 258
        default: 308
        }
        let defaultAspect: CGFloat = switch system {
        case .gb, .gbc: 10 / 9
        case .gba: 3 / 2
        case .psp, .wiiu, .nintendoSwitch: 16 / 9
        case .vita: 960 / 544
        case .nds: 2 / 3
        case .n3ds: 400 / 480
        default: 4 / 3
        }
        let aspect = displayAspect.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            ?? (wideDS ? (system == .n3ds ? DualScreenLayout.touchTopRight : .largeRight).aspect(system: system, landscape: true) : defaultAspect)
        // The 3DS in landscape with the touch screen at the top right, after ZETA: shortcuts above the screens, the
        // buttons under the touch screen.
        let touchTopRight = wideDS && system == .n3ds && DualScreenLayout.matching(aspect: aspect, system: .n3ds) == .touchTopRight

        // Fill the screen: portrait housings grow taller (first to let the picture use the full width, then by
        // spreading the controls), landscape ones grow taller for squarer screens such as the open iPhone Duo.
        var top = baseTop, deckHeight: CGFloat = 330, stretch: CGFloat = 1
        let baseWide: CGFloat = wideAdvance ? 404 : 360
        if let fill, fill.width > 0, fill.height > 0, !overlayControls {
            let ratio = fill.height / fill.width
            switch presentation {
            case .portrait:
                let extra = max(0, min(390 * ratio, (baseTop + 330) * 1.6) - (baseTop + 330))
                let topExtra = min(extra, max(0, 338 / aspect + 62 + strip - baseTop))
                top += topExtra
                deckHeight += extra - topExtra
            case .landscape:
                // The Game Boy Advance keeps its own silhouette and sits centred; the others grow taller.
                stretch = wideAdvance ? 1 : max(1, min(840 * ratio / baseWide, 1.8))
            case .controls, .pad, .keyboard:
                break
            }
        }
        // The DS over a full-screen picture in portrait, after Delta: both screens across the top, L and R under them
        // with the shortcuts between, the cross and buttons below, MENU, START and SELECT along the bottom.
        let dsOverlayPortrait = overlayControls && presentation == .controls && system == .nds
        if dsOverlayPortrait { deckHeight = 250 }
        let pad = presentation == .pad, keyboard = presentation == .keyboard
        let openDS = !overlayControls && !dsTouchScreenOnly && (presentation == .landscape || presentation == .portrait)
            && (fill.map { Self.opensDS(system, in: $0) } ?? false)
        let upright = presentation == .portrait
        self.openDS = openDS
        let kv = openDS || dsOverlayPortrait ? 1 : (wide ? stretch : (pad || keyboard ? 1 : deckHeight / 330))
        vScale = kv
        if openDS {
            let ratio = fill.map { $0.height / $0.width } ?? (upright ? 1.42 : 0.703)
            size = upright ? CGSize(width: 640, height: max(910, 640 * ratio)) : CGSize(width: 900, height: max(634, 900 * ratio))
        } else if pad {
            // As tall as the screen it fills; the controller keeps its own height at the bottom.
            let ratio = fill.map { $0.width > 0 ? $0.height / $0.width : 1.42 } ?? 1.42
            size = CGSize(width: Self.padSize.width, height: max(Self.padSize.height + 200, Self.padSize.width * ratio))
        } else if keyboard {
            size = Self.keyboardSize
        } else {
            size = CGSize(width: wide ? 840 : 390, height: wide ? baseWide * stretch : (presentation == .portrait ? top : 0) + deckHeight)
        }
        let y: CGFloat = openDS ? 0 : (presentation == .portrait ? top : (pad ? size.height - Self.padSize.height : 0))
        deck = CGRect(x: 0, y: y, width: size.width, height: size.height - y)
        var win: CGRect?
        switch presentation {
        case .controls:
            win = nil
        case .pad:
            // The picture as wide as the screen, centred in the space above the controller.
            win = CGRect(x: 0, y: 0, width: size.width, height: y - strip * 1.3).insetBy(dx: 0, dy: 4).fitting(aspect: aspect)
        case .keyboard:
            // The touch screen in the middle of the strip, under the shoulder bar.
            win = CGRect(x: 302, y: 50, width: 296, height: 222)
        case .landscape:
            let base = wideAdvance ? CGRect(x: 213, y: 58, width: 414, height: 276)
                // Its left edge leaves a clear gap between the bezel and the Circle Pad and cross.
                : touchTopRight ? CGRect(x: 142, y: 40, width: 628, height: 250)
                : (wideDS ? CGRect(x: 140, y: 16, width: 560, height: 282)
                   : (system == .snes && !overlayControls ? CGRect(x: 222, y: 23, width: 396, height: 275)
                      // The Wii keeps HOME, minus and plus beside the screen, as ZETA does, so the screen takes the full
                      // height, centred.
                      : (system == .wii && !overlayControls ? CGRect(x: 180, y: 20, width: 480, height: 320)
                         // The Switch's picture fills its tablet, inside a narrow black border.
                         : (system == .nintendoSwitch && !overlayControls ? CGRect(x: 172, y: 22, width: 496, height: 306)
                            : CGRect(x: 180, y: 23, width: 480, height: 275)))))
            let bay = CGRect(x: base.minX, y: base.minY * stretch, width: base.width, height: base.height * stretch - (wideAdvance || touchTopRight ? 0 : strip))
            // A tall combined DS framebuffer still uses the full height of the glass.
            win = bay.fitting(aspect: aspect)
        case .portrait:
            // The bezel keeps the same margin of shell above it and beside it (about 16 points), so its corners
            // nest evenly inside the housing's.
            let bay = CGRect(x: 26, y: 30, width: 338, height: top - 62 - (sideShortcuts ? 0 : strip))
            win = bay.fitting(aspect: aspect)
        }

        // The open DS: both screens in one tall window, the top one large, the hinge between them.
        if openDS {
            // Each screen centred in its half: the top one above the hinge, the touch screen (with the shortcuts
            // under it) in the space below.
            let width: CGFloat = upright ? 560 : 300, hinge: CGFloat = upright ? 498 : 301
            let touch = width * DualScreenLayout.openParts(upright: upright).touch * 0.75
            let topY = (hinge - 18 - width * 0.75) / 2
            // Room under the touch screen's frame for the row of shortcuts.
            let block = touch + (strip > 0 ? 9 + 44 : 0)
            let touchY = hinge + 18 + max(8, (size.height - hinge - 18 - block) / 2)
            win = CGRect(x: (size.width - width) / 2, y: topY, width: width, height: touchY + touch - topY)
        }
        openHinge = openDS ? (upright ? 498 : 301) : nil
        var dsScreens: [CGRect] = []
        if openDS, let window = win {
            dsScreens = DualScreenLayout.openScreens(in: window.size, upright: upright).map { $0.offsetBy(dx: window.minX, dy: window.minY) }
        } else if let window = win, system == .nds || system == .n3ds, presentation != .controls, !keyboard {
            if system == .nds && dsTouchScreenOnly {
                dsScreens = [window]
            } else {
                let arrangement = wide ? DualScreenLayout.matching(aspect: window.width / window.height, system: system) : .largeRight
                dsScreens = arrangement.screens(system: system, in: window.size, landscape: wide)
                    .map { $0.offsetBy(dx: window.minX, dy: window.minY) }
            }
        }

        let spec = PadSpec.spec(for: system, wii: wiiController)
        // The Wii's HOME goes under the screen, centred, where the housing has room for it there (the open iPhone Duo
        // in landscape); otherwise beside the screen's top left corner.
        var wiiHomeBelow: CGPoint?
        if system == .wii, wide, !overlayControls, let w = win {
            let below = w.maxY + strip + 12
            let room = size.height - below
            if room >= 52 { wiiHomeBelow = CGPoint(x: w.midX, y: below + room / 2) }
        }
        var result: [Control] = []
        func add(_ part: Part, _ group: PadGroup?, _ x: CGFloat, _ cy: CGFloat, _ width: CGFloat, _ height: CGFloat? = nil, raw: Bool = false) {
            let h = height ?? width
            let center = y + (raw ? cy : cy * kv)
            result.append(Control(part: part, group: group, frame: CGRect(x: x - width / 2, y: center - h / 2, width: width, height: h)))
        }
        func point(_ x: CGFloat, _ cy: CGFloat) -> CGPoint { CGPoint(x: x, y: y + cy * kv) }
        /// Where a cluster's centre goes on a housing stretched taller than designed (the open iPhone Duo in
        /// landscape): it moves with the housing, but the clusters spread apart by at most 12%, and a cluster keeps
        /// its own spacing. Use with `raw: true`.
        func mid(_ cy: CGFloat) -> CGFloat { wide ? 180 * kv + (cy - 180) * min(kv, 1.12) : cy * kv }
        func faces(_ x: CGFloat, _ cy: CGFloat, _ factor: CGFloat, size: CGFloat = 1) {
            for face in spec.faces {
                let flat = system == .nes
                // The Game Boy's A sits higher than B on a shallow diagonal.
                let rise: CGFloat = system == .gb ? 0.63 : 1
                let diameter = face.size * factor * size
                add(.face(face), .faces, x + face.x * factor, cy * kv + (flat ? 0 : face.y * factor * rise), diameter, raw: true)
            }
        }
        func shoulders(_ keys: [PadSpec.Key], right: Bool, at cy: CGFloat, center: CGFloat? = nil, width single: CGFloat = 66) {
            let group: PadGroup = right ? .rightShoulders : .leftShoulders
            let width: CGFloat = keys.count > 1 ? 51 : single
            let center: CGFloat = center ?? (right ? (wide ? 764 : 322) : (wide ? 76 : 68))
            for (index, key) in keys.enumerated() {
                add(.key(key), group, center + (CGFloat(index) - CGFloat(keys.count - 1) / 2) * (width + 6), cy, width, 28)
            }
        }
        func systemKeys(_ center: CGFloat, _ cy: CGFloat, spacing: CGFloat = 57) {
            for (index, key) in spec.keys.enumerated() {
                add(.key(key), .keys, center + (CGFloat(index) - CGFloat(spec.keys.count - 1) / 2) * spacing, cy, spacing > 60 ? spacing - 6 : min(50, spacing - 4), 26)
            }
        }
        let ps = system == .ps1 || system == .ps2
        if openDS {
            // The DS Lite opened flat: L and R at the ends of the hinge, the cross left of the touch screen, X/Y/A/B
            // to its right with START over SELECT under them, MENU low beside the touch screen.
            let hinge: CGFloat = upright ? 498 : 301
            let touch = dsScreens.count == 2 ? dsScreens[1] : CGRect(x: 290, y: 354, width: 320, height: 240)
            if let l = spec.leftShoulders.first { add(.key(l), .leftShoulders, 70, hinge, 140, 36) }
            if let r = spec.rightShoulders.first { add(.key(r), .rightShoulders, size.width - 70, hinge, 140, 36) }
            let left = touch.minX / 2, right = (touch.maxX + size.width) / 2
            add(.dpad, .dpad, left, touch.midY - touch.height * 0.06, upright ? 124 : 150)
            faces(right, touch.midY - touch.height * 0.12, upright ? 0.9 : 0.95)
            for key in spec.keys {
                add(.key(key), .keys, right - 18, touch.maxY - (key.pad == .start ? 44 : 14), 84, 26)
            }
            add(.menu, nil, left, touch.maxY - 14, 66, 27)
            // The name in the top left corner of the lower half, under L and over the cross.
            let crossTop = touch.midY - touch.height * 0.06 - (upright ? 62 : 75)
            stamp = point(left, (hinge + 18 + crossTop) / 2)
        } else if dsOverlayPortrait {
            stamp = point(195, -60)
            if let l = spec.leftShoulders.first { add(.key(l), .leftShoulders, 52, 18, 84, 30) }
            if let r = spec.rightShoulders.first { add(.key(r), .rightShoulders, 338, 18, 84, 30) }
            add(.dpad, .dpad, 84, 124, 124)
            faces(300, 122, 0.92)
            for key in spec.keys { add(.key(key), .keys, key.pad == .start ? 195 : 330, 224, 84, 26) }
            add(.menu, nil, 60, 224, 66, 27)
        } else if pad {
            // A controller under the picture, laid out after each console's own pad. Positions are in the
            // controller's coordinates (640 by 300), measured from its top edge.
            switch system {
            case .nes:
                // The NES pad: d-pad, the striped middle with SELECT and START, B and A in their tiles.
                stamp = point(508, 74)
                add(.dpad, .dpad, 124, 168, 150)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 287 : 353, 205, 48, 28) }
                faces(510, 196, 1.08, size: 0.92)
                add(.menu, nil, 96, 52, 61, 27)
            case .snes:
                stamp = point(320, 112)
                shoulders(spec.leftShoulders, right: false, at: 26, center: 96, width: 150)
                shoulders(spec.rightShoulders, right: true, at: 26, center: 544, width: 150)
                add(.dpad, .dpad, 128, 170, 146)
                faces(508, 170, 1.04)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 290 : 352, 232, 52, 42) }
                add(.menu, nil, 320, 34, 61, 27)
            case .gbc:
                // After Delta's Game Boy Color pad: the cross at the left, B and A rising at the right, MENU,
                // SELECT and START in a row low in the middle.
                stamp = point(320, 70)
                add(.dpad, .dpad, 112, 160, 156)
                faces(538, 160, 1.12)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 320 : 398, 246, 56, 30) }
                add(.menu, nil, 238, 246, 64, 27)
            case .genesis:
                stamp = point(320, 200)
                add(.dpad, .dpad, 132, 158, 176)
                faces(482, 188, 1.06, size: 0.9)
                systemKeys(452, 80)
                add(.menu, nil, 84, 276, 61, 27)
            case .n64:
                // After the N64 pad seen whole: L and R across the top corners, the stick at the left, START over the
                // d-pad beside it, the C diamond in the middle, Z above B and A at the right, MENU low in the middle.
                stamp = point(320, 26)
                for key in spec.leftShoulders {
                    if key.label == "Z" { add(.key(key), .leftShoulders, 572, 118, 54, 54) }
                    else { add(.key(key), .leftShoulders, 70, 22, 132, 32) }
                }
                for key in spec.rightShoulders { add(.key(key), .rightShoulders, 570, 22, 132, 32) }
                add(.stick(0), .leftStick, 92, 166, 140)
                for key in spec.keys { add(.key(key), .keys, 250, 70, 40, 40) }
                add(.dpad, .dpad, 250, 200, 118)
                let spots: [String: (CGFloat, CGFloat, CGFloat)] = [
                    "C up": (396, 80, 42), "C left": (352, 124, 42), "C right": (440, 124, 42), "C down": (396, 168, 42),
                    "B": (508, 180, 56), "A": (592, 212, 56)]
                for face in spec.faces { if let spot = spots[face.label] { add(.face(face), .faces, spot.0, spot.1, spot.2) } }
                add(.menu, nil, 396, 266, 58, 24)
            default:
                // The Game Boy Advance: shoulders over the top corners, SELECT and START low in the middle.
                stamp = point(320, 112)
                shoulders(spec.leftShoulders, right: false, at: 26, center: 96, width: 140)
                shoulders(spec.rightShoulders, right: true, at: 26, center: 544, width: 140)
                add(.dpad, .dpad, 132, 170, 150)
                faces(506, 168, 1.08)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 290 : 350, 240, 44, 46) }
                add(.menu, nil, 320, 40, 61, 27)
            }
        } else if keyboard {
            // The DS Lite's lower half laid flat: L and R at the ends of the hinge bar, the cross at the left of the
            // touch screen, X/Y/A/B at its right with START and SELECT under them, MENU beside the screen.
            stamp = point(92, 276)
            // L and R are the two ends of the bar across the top.
            if let l = spec.leftShoulders.first { add(.key(l), .leftShoulders, 70, 18, 140, 36) }
            if let r = spec.rightShoulders.first { add(.key(r), .rightShoulders, 830, 18, 140, 36) }
            add(.dpad, .dpad, 150, 168, 150)
            faces(762, 150, 0.95)
            for key in spec.keys { add(.key(key), .keys, 707, key.pad == .start ? 236 : 268, 84, 26) }
            add(.menu, nil, 232, 270, 66, 27)
        } else if system == .wii && wiiController == .sideways {
            // The Remote held sideways, laid out as ZETA does: a big cross on the left, 1 above, 2 left of, A right of
            // and B below the centre on the right. The stick tilts the Remote.
            let center = wide ? CGPoint(x: 740, y: 170) : CGPoint(x: 296, y: 150)
            for face in spec.faces {
                add(.face(face), .faces, center.x + face.x, mid(center.y) + face.y, face.size, raw: true)
            }
            if let shake = spec.leftShoulders.first { add(.key(shake), .leftShoulders, wide ? 88 : 60, 40, 66, 26) }
            add(.dpad, .dpad, wide ? 100 : 98, mid(wide ? 170 : 152), wide ? 140 : 136, raw: true)
            add(.stick(0), .leftStick, wide ? 100 : 92, mid(wide ? 300 : 266), wide ? 84 : 92, raw: true)
            for key in spec.keys {
                // With HOME under the screen, minus and plus sit either side of it.
                if let home = wiiHomeBelow, key.label == "−" || key.label == "+" {
                    add(.key(key), .keys, home.x + (key.label == "−" ? -62 : 62), home.y, 44, 44, raw: true)
                    continue
                }
                let spot = wide ? Self.wiiWideKeySpot(key.label, overlay: overlayControls) : CGPoint(x: key.label == "−" ? 134 : 256, y: 40)
                add(.key(key), .keys, spot.x, spot.y, 44, 44)
            }
            if let home = wiiHomeBelow { add(.menu, nil, home.x, home.y, 44, 44, raw: true) }
            else { add(.menu, nil, wide ? Self.wiiWideHome.x : 195, wide ? Self.wiiWideHome.y : 40, 44, 44) }
            stamp = point(wide ? 760 : 296, wide ? 318 : 268)
        } else if system == .wii && wiiController == .classic {
            // The Classic Controller: L and ZL, R and ZR along the top, the cross and the four face buttons either side,
            // two sticks low in the middle, minus, HOME and plus between.
            // Over a full-screen picture in landscape the shortcuts sit under the shoulder buttons, so L and ZL (ZR and
            // R) go side by side in one row and the rest moves down, leaving the shortcuts their own row.
            let row = wide && overlayControls
            for (index, key) in spec.leftShoulders.enumerated() {
                if row { add(.key(key), .leftShoulders, index == 0 ? 60 : 128, 30, index == 0 ? 64 : 60, 28) }
                else { add(.key(key), .leftShoulders, wide ? 88 : 56, (wide ? 34 : 28) + CGFloat(index) * 34, index == 0 ? 76 : 60, 26) }
            }
            for (index, key) in spec.rightShoulders.enumerated() {
                if row { add(.key(key), .rightShoulders, index == 1 ? 780 : 712, 30, index == 1 ? 64 : 60, 28) }
                else { add(.key(key), .rightShoulders, wide ? 752 : 334, (wide ? 34 : 28) + CGFloat(1 - index) * 34, index == 1 ? 76 : 60, 26) }
            }
            // Over a full-screen picture the cross is nearly as big as the Sideways Remote's, still clear of the
            // shortcuts above and the stick below.
            add(.dpad, .dpad, wide ? 88 : 84, mid(row ? 180 : (wide ? 154 : 148)), wide ? (row ? 124 : 104) : 108, raw: true)
            // The face buttons sit high enough that b keeps clear of the right stick below them.
            let center = row ? CGPoint(x: 752, y: 184) : (wide ? CGPoint(x: 752, y: 154) : CGPoint(x: 306, y: 150))
            for face in spec.faces { add(.face(face), .faces, center.x + face.x, mid(center.y) + face.y, face.size, raw: true) }
            add(.stick(0), .leftStick, wide ? 88 : 136, mid(row ? 304 : (wide ? 284 : 268)), row ? 76 : (wide ? 84 : 88), raw: true)
            add(.stick(1), .rightStick, wide ? 752 : 244, mid(row ? 304 : (wide ? 284 : 268)), row ? 76 : (wide ? 84 : 88), raw: true)
            for key in spec.keys {
                // With HOME under the screen, minus and plus sit either side of it.
                if let home = wiiHomeBelow, key.label == "−" || key.label == "+" {
                    add(.key(key), .keys, home.x + (key.label == "−" ? -62 : 62), home.y, 44, 44, raw: true)
                    continue
                }
                let spot = wide ? Self.wiiWideKeySpot(key.label, overlay: overlayControls) : CGPoint(x: key.label == "−" ? 146 : 244, y: 52)
                add(.key(key), .keys, spot.x, spot.y, wide ? 44 : 40, wide ? 44 : 40)
            }
            if let home = wiiHomeBelow { add(.menu, nil, home.x, home.y, 44, 44, raw: true) }
            else { add(.menu, nil, row ? 214 : (wide ? Self.wiiWideHome.x : 195), wide ? Self.wiiWideHome.y : 52, wide ? 44 : 40, wide ? 44 : 40) }
            stamp = point(wide ? 88 : 195, wide ? 344 : 96)
        } else if system == .wii {
            // Each hand gets a stick for aiming or swinging its attachment.
            let spots: [String: (CGFloat, CGFloat, CGFloat)] = wide
                ? ["C": (708, 70, 40), "Z": (772, 70, 40), "A": (772, 138, 60), "B": (701, 148, 48)]
                : ["C": (252, 112, 42), "Z": (330, 112, 42), "A": (323, 175, 58), "B": (248, 175, 48)]
            // A and B (and C and Z) keep their spacing: they move as one cluster.
            for face in spec.faces { if let spot = spots[face.label] { add(.face(face), .faces, spot.0, mid(wide ? 110 : 145) + spot.1 - (wide ? 110 : 145), spot.2, raw: true) } }
            if let shake = spec.leftShoulders.first { add(.key(shake), .leftShoulders, wide ? 88 : 60, wide ? 40 : 40, 66, 26) }
            // Measured on the Remote: the cross spans 1.7 times A's diameter, its arms a third of its span.
            add(.dpad, .dpad, wide ? 88 : 92, mid(132), 116, raw: true)
            add(.stick(0), .leftStick, wide ? 88 : 92, mid(wide ? 255 : 250), wide ? 100 : 104, raw: true)
            add(.stick(1), .rightStick, wide ? 747 : 309, mid(wide ? 236 : 261), 76, raw: true)
            for key in spec.keys {
                // With HOME under the screen, minus and plus sit either side of it.
                if let home = wiiHomeBelow, key.label == "−" || key.label == "+" {
                    add(.key(key), .keys, home.x + (key.label == "−" ? -62 : 62), home.y, 44, 44, raw: true)
                    continue
                }
                let spot: (CGFloat, CGFloat, CGFloat, CGFloat)
                switch key.label {
                // − and + are small round buttons either side of HOME, as on the Remote.
                case "−": spot = wide ? (Self.wiiWideKeySpot("−", overlay: overlayControls).x, Self.wiiWideKeySpot("−").y, 44, 44) : (134, 40, 44, 44)
                case "+": spot = wide ? (Self.wiiWideKeySpot("+").x, Self.wiiWideKeySpot("+").y, 44, 44) : (256, 40, 44, 44)
                // 1 and 2 step right, clear of plus at the screen's corner.
                case "1": spot = wide ? (738, 318, 40, 40) : (177, 287, 38, 38)
                default: spot = wide ? (794, 318, 40, 40) : (229, 287, 38, 38)
                }
                add(.key(key), .keys, spot.0, spot.1, spot.2, spot.3)
            }
            // MENU is the Remote's round HOME button.
            if let home = wiiHomeBelow { add(.menu, nil, home.x, home.y, 44, 44, raw: true) }
            else { add(.menu, nil, wide ? Self.wiiWideHome.x : 195, wide ? Self.wiiWideHome.y : 40, 44, 44) }
            stamp = point(wide ? 88 : 195, wide ? 336 : 92)
        } else if system == .nintendoSwitch && !overlayControls && (wide || upright) {
            // The Switch in handheld mode, after the Joy-Con: on the left minus, the stick, four round direction
            // buttons and Capture; on the right plus, X/Y/A/B, the stick and HOME (Texel's menu). ZL and L, R and ZR are
            // tabs across the top of each Joy-Con. In portrait the two Joy-Con sit side by side under the screen.
            let zl = spec.leftShoulders.first { $0.label == "ZL" }, l = spec.leftShoulders.first { $0.label == "L" }
            let r = spec.rightShoulders.first { $0.label == "R" }, zr = spec.rightShoulders.first { $0.label == "ZR" }
            if wide {
                // Inside the Joy-Con's rounded top corners.
                if let zl { add(.key(zl), .leftShoulders, 55, 34, 54, 28) }
                if let l { add(.key(l), .leftShoulders, 111, 34, 54, 28) }
                if let r { add(.key(r), .rightShoulders, 729, 34, 54, 28) }
                if let zr { add(.key(zr), .rightShoulders, 785, 34, 54, 28) }
                add(.stick(0), .leftStick, 72, mid(124), 82, raw: true)
                add(.dpad, .dpad, 72, mid(240), 100, raw: true)
                if spec.rightStick { add(.stick(1), .rightStick, 768, mid(244), 82, raw: true) }
                for face in spec.faces {
                    add(.face(face), .faces, 768 + face.x * 0.9, mid(132) + face.y * 0.9, face.size * 0.9, raw: true)
                }
                for key in spec.keys { add(.key(key), .keys, key.label == "+" ? 723 : 117, 72, 28, 28) }
                add(.menu, nil, 722, mid(320), 36, 36, raw: true)
                captureSpot = CGPoint(x: 118, y: y + mid(320))
                // Nothing printed on the front: it is all glass, as on the console.
                stamp = CGPoint(x: -200, y: -200)
            } else {
                if let zl { add(.key(zl), .leftShoulders, 54, 30, 74, 32) }
                if let l { add(.key(l), .leftShoulders, 130, 30, 74, 32) }
                if let r { add(.key(r), .rightShoulders, 260, 30, 74, 32) }
                if let zr { add(.key(zr), .rightShoulders, 336, 30, 74, 32) }
                add(.stick(0), .leftStick, 92, 134, 86)
                add(.dpad, .dpad, 92, 244, 104)
                if spec.rightStick { add(.stick(1), .rightStick, 298, 246, 86) }
                faces(298, 132, 1)
                for key in spec.keys { add(.key(key), .keys, key.label == "+" ? 230 : 160, 70, 28, 28) }
                add(.menu, nil, 232, 304, 36, 36)
                captureSpot = point(158, 304)
                // No room for the name: the screen fills the tablet and the Joy-Con are full.
                stamp = CGPoint(x: -200, y: -200)
            }
        } else if system == .wiiu {
            // After the GamePad, with ZETA's shoulder tabs: ZL and L joined in the top left corner, R and ZR in the top
            // right, the sticks above the cross and the four buttons, minus, HOME and plus along the bottom.
            let zl = spec.leftShoulders.first { $0.label == "ZL" }, l = spec.leftShoulders.first { $0.label == "L" }
            let r = spec.rightShoulders.first { $0.label == "R" }, zr = spec.rightShoulders.first { $0.label == "ZR" }
            let tab: CGFloat = wide ? 76 : 80, tabY: CGFloat = wide ? 24 : 26, tabH: CGFloat = wide ? 32 : 34
            let leftEdge: CGFloat = wide ? 32 : 4, rightEdge: CGFloat = wide ? 808 : 386
            if let zl { add(.key(zl), .leftShoulders, leftEdge + tab / 2, tabY, tab, tabH) }
            if let l { add(.key(l), .leftShoulders, leftEdge + tab * 1.5 - (wide ? 4 : 0), tabY, wide ? tab - 8 : tab, tabH) }
            if let r { add(.key(r), .rightShoulders, rightEdge - tab * 1.5 + (wide ? 4 : 0), tabY, wide ? tab - 8 : tab, tabH) }
            if let zr { add(.key(zr), .rightShoulders, rightEdge - tab / 2, tabY, tab, tabH) }
            // Over a full-screen picture in landscape the shortcuts take a row under the shoulder tabs, so the sticks and
            // the rest sit lower and a little smaller, L3 and R3 move beside the sticks, minus and plus to the corners.
            let ov = wide && overlayControls
            // On a tall landscape screen (the open iPhone Duo) the left stick and the cross sit lower and closer
            // together, as Hernan sketched: the stick about halfway down, a bigger cross below it.
            let tall = wide && !overlayControls && kv > 1.2
            add(.stick(0), .leftStick, wide ? (tall ? 84 : 88) : 80, tall ? size.height * 0.52 : mid(ov ? 156 : 100), ov ? 72 : 80, raw: true)
            // The right side follows on tall screens: the stick lower, the buttons below it, B well clear of R3 and plus.
            if spec.rightStick { add(.stick(1), .rightStick, wide ? 752 : 310, tall ? size.height * 0.48 : mid(ov ? 156 : 100), ov ? 72 : 80, raw: true) }
            // In portrait the cross is a little bigger: there is room between the stick above and L3 below.
            add(.dpad, .dpad, wide ? (ov ? 88 : (tall ? 90 : 92)) : 86, tall ? size.height * 0.75 : mid(ov ? 258 : (wide ? 220 : 210)),
                ov ? 90 : (wide ? (tall ? 110 : 100) : 118), raw: true)
            // The swap key only when both pictures show, and not over a full-screen picture.
            let bothScreens = !overlayControls && win.map { WiiUScreens.isStacked($0.width / $0.height) } == true
            // In landscape with both screens, HOME sits left of the smaller GamePad screen and the swap key right of it.
            let lower = wide && bothScreens ? win.map { WiiUScreens.screens(in: $0)[1] } : nil
            let besideLower = lower.map { (left: $0.minX - 9 - 34, right: $0.maxX + 9 + 32, y: $0.midY + 10) }
            let center = ov ? CGPoint(x: 752, y: 258) : (wide ? CGPoint(x: 752, y: 226) : CGPoint(x: 306, y: 208))
            for face in spec.faces {
                let k: CGFloat = ov ? 0.86 : 1
                add(.face(face), .faces, center.x + face.x * k, (tall ? size.height * 0.70 : mid(center.y)) + face.y * k, face.size * k, raw: true)
            }
            for key in spec.keys {
                switch key.label {
                case "−": add(.key(key), .keys, ov ? 40 : (wide ? 52 : 150), ov ? 334 : (wide ? 322 : 296), 40, 40)
                case "+": add(.key(key), .keys, ov ? 800 : (wide ? 788 : 240), ov ? 334 : (wide ? 322 : 296), 40, 40)
                // The stick clicks as pills in the bottom row, beside minus and plus.
                case "L3": add(.key(key), .keys, ov ? 162 : (wide ? 124 : 54), ov ? 156 : (wide ? 322 : 296), ov ? 50 : 56, 28)
                case "R3": add(.key(key), .keys, ov ? 678 : (wide ? 716 : 336), ov ? 156 : (wide ? 322 : 296), ov ? 50 : 56, 28)
                case PadSpec.Key.swapScreens where bothScreens:
                    // Right of the GamePad screen in landscape; above HOME, between the cross and the buttons, in portrait.
                    if let spot = besideLower { add(.key(key), .keys, spot.right, spot.y, 40, 40, raw: true) }
                    else { add(.key(key), .keys, wide ? 474 : 195, wide ? 330 : 242, 40, 40) }
                default: break
                }
            }
            if let spot = besideLower { add(.menu, nil, spot.left, spot.y, 44, 44, raw: true) }
            else { add(.menu, nil, wide ? 420 : 195, wide ? 330 : 296, 44, 44) }
            // In landscape the name sits in the gap between the stick and the cross, which keep their spacing on taller
            // screens (`mid`), so it follows them rather than the housing's height.
            var name = wide ? CGPoint(x: 88, y: y + mid(160)) : point(195, 100)
            // Clear shells: low, left of HOME; with both screens (HOME beside them) centred under the screens.
            if wide && !overlayControls { clearStamp = besideLower == nil ? point(332, 330) : CGPoint(x: 420, y: size.height - 24) }
            // On a tall landscape screen the name goes centred along the bottom, under the (lower) screen, for every finish.
            if tall, let w = win {
                let under = (besideLower != nil ? WiiUScreens.screens(in: w)[1].maxY : w.maxY) + strip + 22
                // With one screen HOME sits at the bottom centre, so the name goes between the screen and HOME.
                let floor = besideLower != nil ? size.height : y + 330 * kv - 24
                name = CGPoint(x: w.midX, y: (under + floor) / 2)
                clearStamp = name
            }
            stamp = name
        } else if system == .dreamcast {
            shoulders(spec.leftShoulders, right: false, at: 44, center: wide ? 82 : 72)
            shoulders(spec.rightShoulders, right: true, at: 44, center: wide ? 758 : 318)
            add(.stick(0), .leftStick, wide ? 86 : 84, 133, 92)
            add(.dpad, .dpad, wide ? 86 : 84, 250, 82)
            faces(wide ? 753 : 300, 170, 0.85)
            for key in spec.keys { add(.key(key), .keys, wide ? 748 : 195, 268, 54, 28) }
            add(.menu, nil, wide ? 85 : 195, wide ? 327 : 45, 60, 26)
            stamp = point(wide ? 420 : 195, wide ? 330 : 101)
        } else if system == .gamecube {
            // Main stick and d-pad on the left; the big green A ringed by B and the X and Y kidneys, the yellow C stick
            // below them, a small round START between the halves, Z beside the shoulders.
            let spots: [String: (CGFloat, CGFloat, CGFloat)] = wide
                ? ["A": (752, 162, 60), "B": (694, 210, 36), "X": (808, 156, 40), "Y": (752, 100, 40)]
                // Portrait after Dolphin's GameCube layout: A big, B small to its lower left, X and Y as beans round A.
                : ["A": (276, 186, 70), "B": (212, 206, 42), "X": (348, 154, 40), "Y": (268, 122, 40)]
            for face in spec.faces {
                // X and Y are beans round A, as on the pad: Y wide above it a little to the left, X tall to its right.
                let a = spots["A"]!
                if face.label == "Y" || face.label == "X" {
                    let r = a.2 / 2, reach = r * 1.85, angle = (face.label == "Y" ? -106.0 : -13.0) * Double.pi / 180
                    let long = r * 2.4, short = r * 1.32
                    add(.face(face), .faces, a.0 + reach * CGFloat(cos(angle)), a.1 + reach * CGFloat(sin(angle)),
                        face.label == "Y" ? long : short, face.label == "Y" ? short : long)
                } else if let spot = spots[face.label] { add(.face(face), .faces, spot.0, spot.1, spot.2) }
            }
            if wide {
                for key in spec.leftShoulders { add(.key(key), .leftShoulders, 76, 53, 66, 28) }
                for key in spec.rightShoulders {
                    if key.label == "Z" { add(.key(key), .rightShoulders, 690, 53, 56, 28) }
                    else { add(.key(key), .rightShoulders, 764, 53, 66, 28) }
                }
                if overlayControls {
                    // Over a full-screen picture: the stick well below the shortcut row and the d-pad lower right of it,
                    // as on the pad, clear of MENU. Placed low enough that `overlayPush` has nothing to add.
                    add(.stick(0), .leftStick, 84, 204, 92)
                    add(.dpad, .dpad, 168, 300, 76)
                } else {
                    add(.stick(0), .leftStick, 88, 150, 100)
                    add(.dpad, .dpad, 88, 262, 80)
                }
                add(.stick(1), .rightStick, 760, 268, 64)
                for key in spec.keys { add(.key(key), .keys, 690, 256, 30, 30) }
            } else {
                // START top left, Z and R top right, L over the stick, the d-pad and C stick side by side along the
                // bottom, as Dolphin places them.
                for key in spec.leftShoulders { add(.key(key), .leftShoulders, 80, 92, 84, 28) }
                for key in spec.rightShoulders {
                    if key.label == "Z" { add(.key(key), .rightShoulders, 330, 26, 70, 28) }
                    else { add(.key(key), .rightShoulders, 330, 90, 84, 28) }
                }
                add(.stick(0), .leftStick, 80, 170, 96)
                add(.dpad, .dpad, 140, 272, 104)
                add(.stick(1), .rightStick, 252, 278, 76)
                for key in spec.keys { add(.key(key), .keys, 52, 30, 34, 34) }
            }
            add(.menu, nil, wide ? 88 : 195, wide ? 322 : 45, wide ? 66 : 58, 27)
            stamp = point(wide ? 420 : 200, wide ? 338 : 96)
        } else if system == .n64 {
            // Stick and d-pad on the left; Z, B and A in a triangle over the yellow C buttons on the right; a round red
            // START between them, labelled underneath.
            let faceSpots: [String: (CGFloat, CGFloat, CGFloat)] = wide
                ? ["B": (712, 132, 52), "A": (770, 168, 58),
                   "C up": (760, 232, 34), "C left": (729, 263, 34), "C right": (791, 263, 34), "C down": (760, 294, 34)]
                : ["B": (256, 138, 54), "A": (322, 152, 58),
                   "C up": (300, 216, 38), "C left": (266, 250, 38), "C right": (334, 250, 38), "C down": (300, 284, 38)]
            for face in spec.faces { if let spot = faceSpots[face.label] { add(.face(face), .faces, spot.0, spot.1, spot.2) } }
            for key in spec.leftShoulders {
                if key.label == "Z" { add(.key(key), .leftShoulders, wide ? 792 : 300, wide ? 104 : 88, 42, 42) }
                else { add(.key(key), .leftShoulders, wide ? 76 : 68, wide ? 53 : 45, 66, 28) }
            }
            for key in spec.rightShoulders { add(.key(key), .rightShoulders, wide ? 764 : 322, wide ? 53 : 45, 66, 28) }
            add(.stick(0), .leftStick, wide ? 88 : 92, wide ? 150 : 124, wide ? 100 : 108)
            add(.dpad, .dpad, wide ? 88 : 92, wide ? 262 : 252, wide ? 82 : 92)
            // Over a full-screen picture START joins MENU along the top, leaving the lower corners to the shortcuts.
            for key in spec.keys {
                if wide && overlayControls { add(.key(key), .keys, 484, 22, 34, 34, raw: true) }
                else { add(.key(key), .keys, wide ? 700 : 195, wide ? 200 : 214, 34, 34) }
            }
            add(.menu, nil, wide ? 88 : 195, wide ? 322 : 45, wide ? 66 : 58, 27)
            stamp = point(wide ? 420 : 195, wide ? 338 : 92)
        } else if touchTopRight {
            // After ZETA: the Circle Pad high and the cross low on the left, kept clear of the middle of each edge
            // where the Dynamic Island sits; X, Y, A and B under the touch screen with L beside B and R beside A;
            // SELECT, MENU and START centred under the top screen.
            let top = dsScreens.first ?? CGRect(x: 142, y: 40, width: 408, height: 245)
            let touch = dsScreens.count == 2 ? dsScreens[1] : CGRect(x: 545, y: 40, width: 222, height: 167)
            stamp = point(66, 180)
            add(.stick(0), .leftStick, 67, mid(88), 86, raw: true)
            // On a tall screen (the open iPhone Duo) the cross goes under the screens' lower left corner, where there
            // is room for a big one; otherwise it sits low on the left, below the name, short of the bezel.
            let underScreens = size.height - (top.maxY + 14)
            if underScreens >= 150 {
                add(.dpad, .dpad, 124, top.maxY + 14 + underScreens / 2 - 4, min(124, underScreens - 44), raw: true)
            } else {
                add(.dpad, .dpad, 70, mid(276), 100, raw: true)
            }
            let center = CGPoint(x: touch.midX - 14, y: touch.maxY + 72)
            for face in spec.faces {
                add(.face(face), .faces, center.x + face.x * 0.86, center.y + face.y * 0.86, face.size * 0.88, raw: true)
            }
            // ZL beside L, ZR above R.
            for key in spec.leftShoulders {
                add(.key(key), .leftShoulders, center.x - (key.label == "ZL" ? 148 : 92), center.y + 52, 50, 26, raw: true)
            }
            for key in spec.rightShoulders {
                add(.key(key), .rightShoulders, center.x + 112, center.y + (key.label == "ZR" ? -14 : 22), 50, 26, raw: true)
            }
            let row = top.maxY + (size.height - top.maxY) / 2 + 2
            for key in spec.keys { add(.key(key), .keys, top.midX + (key.pad == .select ? -66 : 66), row, 52, 26, raw: true) }
            add(.menu, nil, top.midX, row - 2, 34, 34, raw: true)
        } else if wideDS {
            // The screens take the middle at full height; the hands hold the two flanks, as on the original.
            stamp = point(420, 333)
            shoulders(spec.leftShoulders, right: false, at: 34, center: 70)
            shoulders(spec.rightShoulders, right: true, at: 34, center: 770)
            if spec.leftStick {
                add(.stick(0), .leftStick, 70, 124, 80)
                add(.dpad, .dpad, 70, 224, 74)
            } else {
                add(.dpad, .dpad, 70, 150, 96)
            }
            faces(770, 158, 0.80)
            if system == .nds {
                // Round START above round SELECT, under Y and B, each name printed to its right.
                for key in spec.keys { add(.key(key), .keys, 771, 250 * kv + (key.pad == .start ? -15 : 15), 84, 26, raw: true) }
            } else {
                for (index, key) in spec.keys.enumerated() { add(.key(key), .keys, 743 + CGFloat(index) * 55, 268, 48, 26) }
            }
            // The 3DS's MENU is a small square key like its POWER button.
            if system == .n3ds { add(.menu, nil, 70, 300, 34, 34) } else { add(.menu, nil, 70, 310, 64, 27) }
        } else if wideAdvance {
            stamp = point(752, 350)
            // The rockers ride the housing's top edge from the corner inwards.
            if let l = spec.leftShoulders.first { add(.key(l), .leftShoulders, 110, 50, 200, 100, raw: true) }
            if let r = spec.rightShoulders.first { add(.key(r), .rightShoulders, 730, 50, 200, 100, raw: true) }
            let housing = ConsoleShellArtwork.advanceHousing(size: size)
            for i in result.indices where result[i].group == .leftShoulders || result[i].group == .rightShoulders { result[i].housing = housing }
            // As on the AGB: the d-pad high on the left with START above SELECT under it, B and A almost level high
            // on the right (A a little higher), the screen as large as the flanks allow.
            add(.dpad, .dpad, 108, 156, 126)
            for face in spec.faces {
                add(.face(face), .faces, face.label == "A" ? 768 : 700, face.label == "A" ? 166 : 190, 62)
            }
            for key in spec.keys { add(.key(key), .keys, 116, key.pad == .start ? 268 : 310, 96, 32) }
            add(.menu, nil, 716, 96, 91, 33)
        } else if wide && ps {
            // Shoulders across the top corners (L1 wide, L2 narrow), the d-pad and face buttons on their plates, both
            // sticks below them, and SELECT and START under the display.
            stamp = point(420, 340)
            for (index, key) in spec.leftShoulders.enumerated() { add(.key(key), .leftShoulders, index == 0 ? 62 : 138, 32, index == 0 ? 84 : 52, 28) }
            for (index, key) in spec.rightShoulders.enumerated() { add(.key(key), .rightShoulders, index == 0 ? 702 : 778, 32, index == 0 ? 52 : 84, 28) }
            add(.dpad, .dpad, 90, 142, 104)
            faces(750, 142, 0.8)
            add(.stick(0), .leftStick, 92, 262, 82)
            add(.stick(1), .rightStick, 748, 262, 82)
            for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 238 : 602, 332, 50, 36) }
            add(.menu, nil, 92, 336, 60, 24)
        } else if wide && system == .nes {
            // The NES face split across the flanks: the d-pad on its plate at the left; B and A over the framed
            // rubber keys at the right.
            // Each group is centred in the free space between the housing's edge and the screen's bezel, which
            // narrows as the screen grows on squarer displays.
            stamp = point(420, 338)
            let bay = win ?? CGRect(x: 180, y: 0, width: 480, height: 1)
            let leftMid = (16 + bay.minX - 24) / 2, rightMid = (bay.maxX + 24 + 824) / 2
            add(.dpad, .dpad, leftMid, 160, min(104, bay.minX - 24 - 16 - 36))
            faces(rightMid, 140, 0.84, size: 0.84)
            for key in spec.keys { add(.key(key), .keys, rightMid + (key.pad == .select ? -23 : 23), 268, 40, 26) }
            add(.menu, nil, leftMid, 318, 66, 28)
        } else if wide && (system == .gb || system == .gbc) {
            // Sized from the height, as Delta's skins are: the cross spans about a third of it and each of B and A
            // about a sixth, whatever the screen.
            let h = size.height
            // On very tall housings (the open Duo) they stop growing, so the screen keeps most of the width.
            let unit = min(h, 470)
            let cross = unit * 0.40
            let factor = unit * 0.165 / 64
            func facesAt(_ x: CGFloat, _ y: CGFloat) { faces(x, y / kv, factor) }
            if system == .gb {
                // The cross up on the left with SELECT and START tilted beneath it; B and A on the right over the
                // speaker slots.
                stamp = point(420, 338)
                add(.dpad, .dpad, 20 + cross / 2, h * 0.36, cross, raw: true)
                facesAt(size.width - 20 - unit * 0.0825 - 40 * factor, h * 0.44)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 64 : 124, h * 0.78, 52, 34, raw: true) }
                add(.menu, nil, 94, h * 0.93, 62, 26, raw: true)
            } else {
                // After Delta's Game Boy Color: MENU top left, the cross low on the left, A and B low on the right,
                // SELECT and START under the screen.
                stamp = CGPoint(x: size.width - 88, y: h * 0.09)
                add(.dpad, .dpad, 20 + cross / 2, h * 0.72, cross, raw: true)
                facesAt(size.width - 20 - unit * 0.0825 - 40 * factor, h * 0.74)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 380 : 460, h * 0.935, 56, 30, raw: true) }
                add(.menu, nil, 80, h * 0.09, 64, 27, raw: true)
            }
        } else if wide && system == .snes {
            // After the Super NES pad: long pale L and R pills at the top corners, the d-pad in a round dish, the
            // face plate on the right, SELECT and START tilted low on each flank with their names below.
            stamp = point(420, 338)
            shoulders(spec.leftShoulders, right: false, at: 44, center: 98, width: 124)
            shoulders(spec.rightShoulders, right: true, at: 44, center: 742, width: 124)
            add(.dpad, .dpad, 108, 168, 112)
            faces(748, 160, 0.94)
            for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 168 : 672, 302, 52, 42) }
            add(.menu, nil, 62, 322, 66, 28)
        } else if wide && system == .nintendoSwitch && overlayControls {
            // The Switch over a full-screen picture: the shoulder buttons high at the top edge, so the shortcuts under
            // them sit high too and leave X clear; the sticks, cross and buttons below, minus and plus along the bottom.
            stamp = point(420, 338)
            shoulders(spec.leftShoulders, right: false, at: 30)
            shoulders(spec.rightShoulders, right: true, at: 30)
            add(.stick(0), .leftStick, 88, 172, 84)
            add(.dpad, .dpad, 88, 270, 86)
            faces(751, 178, 0.84)
            if spec.rightStick { add(.stick(1), .rightStick, 751, 280, 72) }
            systemKeys(732, 338, spacing: 56)
            add(.menu, nil, 88, 336, 62, 26)
        } else if wide {
            // MENU and the system keys live on the flanks, so nothing sits on the display's bezel.
            stamp = point(420, 338)
            shoulders(spec.leftShoulders, right: false, at: 53)
            shoulders(spec.rightShoulders, right: true, at: 53)
            let primaryStick = system == .gamecube || system == .n3ds || system == .wiiu || system == .nintendoSwitch
            let hasStick = spec.leftStick
            // The Genesis ring is the pad's centrepiece, as large as its button pod is wide.
            add(.dpad, .dpad, system == .genesis ? 96 : 88, hasStick ? (primaryStick ? (system == .nintendoSwitch ? 243 : 239) : 143) : 164,
                hasStick ? (primaryStick ? (system == .nintendoSwitch ? 90 : 75) : 91) : (system == .genesis ? 144 : 111))
            // The PSP's nub is drawn bigger than the console's, so it is easy to find with a thumb.
            if hasStick { add(.stick(0), .leftStick, 88, primaryStick ? 140 : (system == .psp ? 240 : 243), primaryStick ? 87 : (system == .psp ? 92 : 76)) }
            if spec.rightStick { add(.stick(1), .rightStick, 750, system == .wiiu ? 122 : 248, 76) }
            faces(system == .genesis ? 738 : 751, system == .wiiu ? 239 : (spec.rightStick ? 143 : 166),
                  system == .n64 ? 0.88 : (system == .genesis ? 0.8 : 0.84))
            // The PSP's SELECT and START are wide pills with room round their names.
            systemKeys(732, 316, spacing: system == .psp ? 68 : 56)
            // The PSP's MENU sits low to the right of the nub, short of the screen's bezel.
            if system == .psp { add(.menu, nil, 134, 320, 62, 28) } else { add(.menu, nil, 88, 318, 66, 28) }
        } else {
            let homePad = [.nes, .snes, .genesis, .n64, .ps1, .ps2, .gamecube].contains(system)
            // The Mega Drive pad carries its mark in the lower right corner.
            stamp = system == .genesis ? point(318, 284) : (system == .nes ? point(298, 88) : point(195, homePad ? 80 : 52))
            let snes = system == .snes
            if sideShortcuts, dsScreens.count == 2 {
                // As in ZETA: L and R are tabs on the housing's edges, beside the lower part of the touch screen.
                let touch = dsScreens[1]
                // ZL and ZR as shorter tabs just above L and R.
                let tabY = touch.maxY - 34 - y
                for key in spec.leftShoulders {
                    let z = key.label == "ZL"
                    add(.key(key), .leftShoulders, touch.minX / 2, z ? tabY - 50 : tabY, touch.minX, z ? 42 : 52, raw: true)
                }
                for key in spec.rightShoulders {
                    let z = key.label == "ZR"
                    add(.key(key), .rightShoulders, (touch.maxX + size.width) / 2, z ? tabY - 50 : tabY, size.width - touch.maxX, z ? 42 : 52, raw: true)
                }
            } else {
                shoulders(spec.leftShoulders, right: false, at: snes ? 40 : (homePad ? 45 : 46), center: snes ? 78 : nil, width: snes ? 118 : 66)
                shoulders(spec.rightShoulders, right: true, at: snes ? 40 : (homePad ? 45 : 46), center: snes ? 312 : nil, width: snes ? 118 : 66)
            }
            if ps || system == .vita {
                add(.dpad, .dpad, 76, 133, 100)
                faces(311, 133, 0.78)
                add(.stick(0), .leftStick, 77, 243, 75)
                add(.stick(1), .rightStick, 313, 243, 75)
                // SELECT and START side by side between the grips, under the name, as on the pad.
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 170 : 220, 146, 48, 36) }
                add(.menu, nil, 195, 202, 56, 25)
            } else if system == .n64 {
                add(.dpad, .dpad, 73, 144, 88)
                faces(302, 147, 0.88)
                add(.stick(0), .leftStick, 195, 191, 78)
                systemKeys(195, 120)
                add(.menu, nil, 195, 255, 58, 26)
            } else if system == .gamecube || system == .wiiu || system == .nintendoSwitch {
                add(.stick(0), .leftStick, 79, 126, 86)
                // The Switch's cross is drawn bigger: it is the whole d-pad on the overlay.
                if system == .nintendoSwitch { add(.dpad, .dpad, 100, 232, 96) } else { add(.dpad, .dpad, 104, 221, 69) }
                add(.stick(1), .rightStick, system == .wiiu ? 308 : 271, system == .wiiu ? 109 : 222, 68)
                faces(307, system == .wiiu ? 220 : 131, 0.81)
                systemKeys(195, 147, spacing: 42)
                add(.menu, nil, 195, 208, 56, 26)
            } else if system == .psp || system == .n3ds {
                let topStick = system == .n3ds
                add(.dpad, .dpad, 79, topStick ? 220 : 140, topStick ? 74 : 92)
                // The PSP's analogue nub is drawn bigger than the console's, so it is easy to find with a thumb.
                add(.stick(0), .leftStick, system == .psp ? 86 : 82, topStick ? 127 : 236, system == .psp ? 88 : 70)
                faces(295, 158, 0.90)
                if system == .n3ds && !overlayControls {
                    // A larger Circle Pad, as on the console.
                    if let i = result.firstIndex(where: { if case .stick = $0.part { return true }; return false }) {
                        let f = result[i].frame
                        result[i] = Control(part: result[i].part, group: result[i].group, frame: f.insetBy(dx: -9, dy: -9))
                    }
                    // As under the 3DS's touch screen: SELECT and START centred along the bottom; MENU a small square
                    // key low on the right, where the POWER button is.
                    for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 160 : 230, 286, 52, 26) }
                    add(.menu, nil, 338, 282, 34, 34)
                } else {
                    // On the PSP, MENU sits low beside the analogue nub, to its right, with SELECT and START further right
                    // on the same row.
                    systemKeys(system == .psp ? 290 : 249, 264, spacing: system == .psp ? 68 : 57)
                    if system == .psp { add(.menu, nil, 172, 264, 63, 27) } else { add(.menu, nil, 142, 275, 63, 27) }
                }
            } else if system == .nes {
                // After the NES pad: d-pad, the two rubber keys in their frame in the middle, B and A on the right.
                add(.dpad, .dpad, 75, 151, 94)
                faces(304, 151, 0.84, size: 0.84)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 162 : 205, 151, 40, 26) }
                add(.menu, nil, 195, 262, 61, 27)
            } else if system == .snes {
                // The d-pad on the left, the face plate up on the right, SELECT and START tilted between them.
                add(.dpad, .dpad, 92, 178, 112)
                faces(292, 150, 0.94)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 178 : 232, key.pad == .select ? 272 : 258, 52, 42) }
                add(.menu, nil, 62, 292, 61, 27)
            } else if system == .genesis {
                // After the Mega Drive pad: a large ringed d-pad on the left, the A/B/C pod rising to the right
                // with START tilted above it, MENU low in the left corner.
                add(.dpad, .dpad, 100, 158, 150)
                faces(290, 170, 0.9, size: 0.86)
                systemKeys(258, 88)
                add(.menu, nil, 72, 284, 61, 27)
            } else if homePad {
                add(.dpad, .dpad, 73, 163, 93)
                faces(system == .genesis ? 294 : 308, 158, system == .nes ? 0.84 : 0.78)
                systemKeys(190, 154, spacing: 48)
                add(.menu, nil, 190, 207, 61, 27)
            } else if system == .gb {
                // After the DMG: the cross on the left; B and A smaller, A clearly higher; SELECT and START side by
                // side under the gap between them.
                add(.dpad, .dpad, 90, 150, 132)
                faces(298, 158, 0.92)
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 150 : 212, 262, 52, 34) }
                add(.menu, nil, 62, 270, 61, 27)
            } else if system == .gbc {
                // Sized like the Game Boy skins players know: the cross about a third of the width, B and A about
                // a sixth each.
                add(.dpad, .dpad, 104, 160, 156)
                faces(290, 156, 1.06)
                systemKeys(217, 268, spacing: 64)
                add(.menu, nil, 80, 272, 67, 29)
            } else if system == .nds {
                // After the DS Lite: the cross on its own, the X/Y/A/B diamond, and round START above round
                // SELECT under it, their names printed to the right.
                add(.dpad, .dpad, 87, 151, 112)
                faces(294, 148, 0.91)
                for key in spec.keys { add(.key(key), .keys, 287, 244 * kv + (key.pad == .start ? -14 : 14), 84, 26, raw: true) }
                add(.menu, nil, 88, 264, 67, 29)
            } else if system == .gba {
                // After the GBA SP: the d-pad in its round hollow, B and A almost level in a pill-shaped hollow, the
                // speaker's dots between and below them, SELECT and START as small round buttons low in the middle.
                add(.dpad, .dpad, 92, 150, 112)
                for face in spec.faces { add(.face(face), .faces, face.label == "A" ? 324 : 262, face.label == "A" ? 144 : 156, 52) }
                for key in spec.keys { add(.key(key), .keys, key.pad == .select ? 168 : 222, 276, 44, 46) }
                add(.menu, nil, 66, 284, 61, 27)
            } else {
                add(.dpad, .dpad, 87, 151, 112)
                faces(294, 148, 0.91)
                systemKeys(217, 261, spacing: 64)
                add(.menu, nil, 88, 264, 67, 29)
            }
        }
        if overlayControls {
            // A stick button in the middle of the d-pad and of the face buttons, for the analogue sticks the system has.
            // Each moves with its cluster.
            let side: CGFloat = 30
            if spec.leftStick, let pad = result.first(where: { if case .dpad = $0.part { return true }; return false }) {
                // No wider than the cross's arms.
                let small = min(side, pad.frame.width * 0.28)
                result.append(Control(part: .nub(0), group: .dpad,
                                      frame: CGRect(x: pad.frame.midX - small / 2, y: pad.frame.midY - small / 2, width: small, height: small)))
            }
            let faceFrames = result.compactMap { control -> CGRect? in if case .face = control.part { return control.frame }; return nil }
            let faceBox = faceFrames.reduce(CGRect.null) { $0.union($1) }
            let middle = CGPoint(x: faceBox.midX, y: faceBox.midY)
            // Only where the middle of the buttons is empty (a diamond): not on the GameCube, whose A sits there.
            // Not among the Wii Remote and Nunchuk's A, B, C and Z (the Classic Controller keeps it).
            let remote = system == .wii && wiiController == .nunchuk
            if spec.rightStick, !remote, faceFrames.count == 4, !faceFrames.contains(where: { $0.insetBy(dx: -side / 2, dy: -side / 2).contains(middle) }) {
                let box = faceBox
                result.append(Control(part: .nub(1), group: .faces,
                                      frame: CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)))
            }
        }
        controls = result

        // In landscape the screen never grows into the controls beside it: on squarer displays (the open iPhone
        // Duo) it narrows, centred, until its bezel clears every control level with it, leaving a small margin.
        if wide, !overlayControls, !wideAdvance, !wideDS, let full = win {
            let bezel: CGFloat = 9
            var left: CGFloat = 0, right = size.width
            // HOME and the swap key beside the Wii U's GamePad screen sit under the TV picture, not beside it.
            let besideScreens: (Control) -> Bool = { control in
                guard system == .wiiu else { return false }
                if case .menu = control.part { return true }
                if case .key(let key) = control.part { return key.label == PadSpec.Key.swapScreens }
                return false
            }
            for control in result where control.frame.maxY > full.minY && control.frame.minY < full.maxY && !besideScreens(control) {
                // Face clusters carry plates, pods and printed letters past their buttons.
                let reach: CGFloat = control.group == .faces ? 24 : 12
                if control.frame.midX < size.width / 2 { left = max(left, control.frame.maxX + reach) }
                else { right = min(right, control.frame.minX - reach) }
            }
            let half = min(full.midX - left, right - full.midX) - bezel
            if half * 2 < full.width {
                win = CGRect(x: full.midX - half, y: full.minY, width: half * 2, height: full.height).fitting(aspect: full.width / full.height)
            }
        }
        window = win
        fullWidthBezel = sideShortcuts && dsScreens.count == 2
        if touchTopRight, strip > 0, let topScreen = dsScreens.first {
            // On the shell above the top screen, as ZETA does.
            quickBar = CGRect(x: topScreen.minX, y: max(4, (topScreen.minY - 9 - strip) / 2), width: topScreen.width, height: strip)
            quickBarOnShell = true
        } else if sideShortcuts, strip > 0, dsScreens.count == 2, let window = win {
            // Two in the dark beside the top of the touch screen on each side.
            let touch = dsScreens[1]
            let gaps = [CGRect(x: window.minX, y: touch.minY, width: touch.minX - window.minX, height: touch.height),
                        CGRect(x: touch.maxX, y: touch.minY, width: window.maxX - touch.maxX, height: touch.height)]
            let left = (actions.count + 1) / 2
            sideQuickSlots = actions.indices.map { index in
                let gap = gaps[index < left ? 0 : 1]
                let row = CGFloat(index < left ? index : index - left)
                return CGRect(x: gap.minX, y: gap.minY + 10 + row * 42, width: gap.width, height: 34)
            }
            quickBar = nil
        } else if strip > 0, let window = win {
            // Under the picture: across the screens whose lower edges are lowest, or the whole width over a pad.
            let bottom = dsScreens.map(\.maxY).max() ?? window.maxY
            let span = presentation == .pad ? CGRect(x: 0, y: window.maxY, width: size.width, height: 0)
                : (dsScreens.filter { abs($0.maxY - bottom) < 1 }.reduce(CGRect.null) { $0.union($1) }.nilIfNull ?? window)
            // Centred in the bezel below the picture, which runs 46 points under it (20 of rim and the strip itself).
            // Over a pad: centred in the black between the picture and the controller, whatever the picture's shape.
            quickBar = openDS
                ? CGRect(x: 0, y: window.maxY + 9 + (44 - strip) / 2, width: size.width, height: strip)
                : presentation == .pad
                ? CGRect(x: 0, y: (window.maxY + deck.minY - strip) / 2, width: size.width, height: strip)
                : CGRect(x: span.minX, y: span.maxY + 10, width: span.width, height: strip)
        } else {
            quickBar = nil
        }
        // The Wii U's two screens, when the picture asks for both: the TV on top, the GamePad below it.
        if system == .wiiu, let window = win, WiiUScreens.isStacked(window.width / window.height) {
            screens = WiiUScreens.screens(in: window)
        } else {
            screens = dsScreens
        }
    }

    /// Where the full-screen overlay puts its shortcuts, in layout coordinates: in portrait a row just above the
    /// controls; in landscape along the top, two either side of MENU.
    /// In landscape the controls below the shoulder buttons sit `shift` layout points lower on the actual screen;
    /// the spots returned include it.
    func overlayQuickSpots(_ count: Int, shift: CGFloat = 0) -> [CGPoint] {
        guard overlay, count > 0 else { return [] }
        let step: CGFloat = 54
        if system == .nds && !wide {
            // Between L and R, right under the screens.
            return (0..<count).map { CGPoint(x: 195 + (CGFloat($0) - CGFloat(count - 1) / 2) * 42, y: 18) }
        }
        if wide {
            // Half on each side, beside the picture: in the gap between the shoulder button and the d-pad or face
            // buttons below it, centred over them, so the picture keeps the whole height of the screen.
            if system == .n64 {
                // Along the bottom: under the d-pad, and under the C buttons (which rise to make room).
                let y = size.height + shift - 24
                let left = (0..<(count + 1) / 2).map { CGPoint(x: 61 + CGFloat($0) * step, y: y) }
                let right = (0..<(count / 2)).map { CGPoint(x: 733 + CGFloat($0) * step, y: y) }
                return left + right
            }
            func side(_ left: Bool, _ n: Int) -> [CGPoint] {
                guard n > 0 else { return [] }
                let mine = controls.filter { $0.group != nil && ($0.frame.midX < size.width / 2) == left }
                let shoulders = mine.filter { $0.group == .leftShoulders || $0.group == .rightShoulders }
                let body = mine.filter { $0.group != .leftShoulders && $0.group != .rightShoulders }
                let main = body.filter { $0.group == .dpad || $0.group == .faces || $0.group == .leftStick || $0.group == .rightStick }
                let anchor = (main.isEmpty ? body : main).reduce(CGRect.null) { $0.union($1.frame) }
                let top = (body.map(\.frame.minY).min() ?? size.height / 2) + shift
                // Right under the shoulder button (the d-pad or buttons below make room: `overlayPush`), or just above
                // the controls when there is none.
                // About 20 points between the shoulder's touch area and the shortcuts', so pressing L or R never catches one.
                let y = shoulders.map(\.frame.maxY).max().map { $0 + 42 } ?? 30
                // From the outer edge of the controls inwards, keeping clear of the picture in the middle.
                let outer = anchor.isNull ? (left ? 40 : size.width - 40) : (left ? max(30, anchor.minX + 19) : min(size.width - 30, anchor.maxX - 19))
                return (0..<n).map { CGPoint(x: outer + (left ? 1 : -1) * CGFloat($0) * step, y: y) }
            }
            return side(true, (count + 1) / 2) + side(false, count / 2)
        }
        // Above every control, shoulder buttons included.
        let top = controls.filter { $0.group != nil }.map(\.frame.minY).min() ?? size.height / 2
        // Well clear of the controls below, so a thumb working the d-pad doesn't catch one.
        return (0..<count).map { CGPoint(x: size.width / 2 + (CGFloat($0) - CGFloat(count - 1) / 2) * step, y: top - 62) }
    }

    /// How far the d-pad, sticks and face buttons on one side move down in the landscape overlay so the shortcut row
    /// fits between them and the shoulder button above, in layout points (`shift` as for `overlayQuickSpots`).
    func overlayPush(left: Bool, shift: CGFloat, quickCount: Int) -> CGFloat {
        guard overlay, wide, quickCount > 0 else { return 0 }
        if system == .n64 { return left ? 0 : -24 }
        let mine = controls.filter { $0.group != nil && ($0.frame.midX < size.width / 2) == left }
        let lowered = mine.filter { overlayLowered($0) }
        guard let shoulder = mine.filter({ $0.group == .leftShoulders || $0.group == .rightShoulders }).map(\.frame.maxY).max(),
              let top = lowered.map(\.frame.minY).min(), let bottom = lowered.map(\.frame.maxY).max() else { return 0 }
        // A roomy row under the shoulder, but never down into SELECT, START or MENU below.
        // MENU counts too: in landscape it sits low on the left.
        let sideControls = controls.filter { ($0.frame.midX < size.width / 2) == left && ($0.group != nil || !overlayMenuAtTop) }
        // Only what sits under the cluster itself stops it: not keys further in towards the picture.
        let span = lowered.reduce(CGRect.null) { $0.union($1.frame) }
        let below = sideControls.filter { !overlayLowered($0) && $0.group != .leftShoulders && $0.group != .rightShoulders && $0.frame.minY > bottom
            && $0.frame.maxX > span.minX && $0.frame.minX < span.maxX }
        let room = (below.map(\.frame.minY).min() ?? size.height) - bottom - 8
        return max(0, min(60, room, max(24, shoulder + 94 - (top + shift))))
    }

    static func overlayLowers(_ group: PadGroup?) -> Bool {
        group == .dpad || group == .faces || group == .leftStick || group == .rightStick
    }

    /// Whether a control moves down with the d-pad and buttons in the landscape overlay: those groups, and any key
    /// that sits among them (the GameCube's START beside B).
    func overlayLowered(_ control: Control) -> Bool {
        if Self.overlayLowers(control.group) { return true }
        guard control.group == .keys, wide, overlay else { return false }
        let left = control.frame.midX < size.width / 2
        let main = controls.filter { Self.overlayLowers($0.group) && ($0.frame.midX < size.width / 2) == left }
        guard let top = main.map(\.frame.minY).min(), let bottom = main.map(\.frame.maxY).max() else { return false }
        return control.frame.midY > top && control.frame.midY < bottom
    }

    /// The full-screen overlay keeps MENU at the top centre in portrait and for the N64 (beside START); in landscape
    /// the others keep it low on the left, off the picture.
    var overlayMenuAtTop: Bool { (!wide && system != .nds) || system == .n64 }

    /// Where the game picture goes under the full-screen overlay, in the coordinates of the screen it fills, so the
    /// shortcuts never cover the game: above the shortcut row in portrait, below the top strip (MENU and the
    /// shortcuts) in landscape. `scale` is the overlay's scale and `available` the screen size.
    func overlayPictureArea(full: CGRect, available: CGSize, scale: CGFloat, quickCount: Int) -> CGRect {
        guard overlay else { return full }
        if system == .nds && !wide {
            // Both screens fill everything above the controls.
            let top = available.height - size.height * scale
            return CGRect(x: full.minX, y: 0, width: full.width, height: max(1, top - 4))
        }
        guard let row = overlayQuickSpots(quickCount).first else {
            // No shortcuts: the picture still ends above the controls in portrait.
            guard !wide, let top = controls.filter({ $0.group != nil }).map(\.frame.minY).min() else { return full }
            return CGRect(x: full.minX, y: 50, width: full.width, height: max(1, top * scale + available.height - size.height * scale - 60))
        }
        // In landscape the shortcuts sit beside the picture, which keeps the full height.
        if wide { return full }
        let rowY = row.y * scale + available.height - size.height * scale
        // Below MENU at the top, above the shortcuts.
        return CGRect(x: full.minX, y: 50, width: full.width, height: max(1, rowY - 78))
    }

    /// The Wii in landscape, after ZETA: HOME at the top left of the screen, minus and plus at its lower corners.
    /// Far enough out that HOME and its name, and minus and plus, keep clear of the screen's bezel.
    static let wiiWideHome = CGPoint(x: 156, y: 40)
    /// Over a full-screen picture minus moves right, clear of the stick below the cross (no screen bezel to avoid).
    static func wiiWideKeySpot(_ label: String, overlay: Bool = false) -> CGPoint {
        CGPoint(x: label == "−" ? (overlay ? 182 : 156) : 684, y: 322)
    }

    func bleeding(_ insets: EdgeInsets) -> ConsoleSkinLayout {
        var copy = self
        copy.bleed = insets
        // The portrait Switch draws its two Joy-Con across the whole bled width, split at its centre. Where the housing
        // runs into space it can't lay out in (the iPhone Duo's cover screen reserves 84 points on the right for its
        // camera), the controls under the screen spread with the Joy-Con so each cluster stays centred on its
        // Joy-Con. The screen itself keeps clear of the reserved space.
        if system == .nintendoSwitch, presentation == .portrait, !overlay, let window,
           abs(insets.leading - insets.trailing) > 1 {
            let span = size.width + insets.leading + insets.trailing
            func spread(_ x: CGFloat) -> CGFloat { -insets.leading + x / size.width * span }
            // A cluster (the four buttons, the paired shoulder tabs) moves as one, keeping its own spacing; minus, plus and
            // HOME sit on different Joy-Con, so each of those moves by itself.
            var clusterMid: [PadGroup: CGFloat] = [:]
            for group in Set(controls.compactMap(\.group)) where group != .keys {
                let frames = controls.filter { $0.group == group }.map(\.frame)
                if let first = frames.first { clusterMid[group] = frames.dropFirst().reduce(first) { $0.union($1) }.midX }
            }
            copy.controls = controls.map { control in
                guard control.frame.midY > window.maxY else { return control }
                let mid = control.group.flatMap { clusterMid[$0] } ?? control.frame.midX
                var moved = Control(part: control.part, group: control.group,
                                    frame: control.frame.offsetBy(dx: spread(mid) - mid, dy: 0))
                moved.housing = control.housing
                return moved
            }
            copy.captureSpot = captureSpot.map { CGPoint(x: spread($0.x), y: $0.y) }
        }
        return copy
    }

    /// Scale and centre a complete physical housing inside the safe area.
    func scale(in available: CGSize) -> CGFloat {
        max(0.001, min(available.width / size.width, available.height / size.height))
    }
}

extension CGRect {
    var nilIfNull: CGRect? { isNull ? nil : self }

    func fitting(aspect: CGFloat) -> CGRect {
        let w = min(width, height * aspect)
        let h = w / aspect
        return CGRect(x: midX - w / 2, y: midY - h / 2, width: w, height: h)
    }
}

/// The Wii U TV picture with the GamePad's own screen stacked below it, both 16:9, the GamePad a little smaller.
enum WiiUScreens {
    static let gamePadScale: CGFloat = 0.64
    /// The width-to-height ratio of both pictures stacked, which the player asks for when it shows both.
    static let stackedAspect: CGFloat = 16 / (9 * (1 + gamePadScale))

    static func isStacked(_ aspect: CGFloat) -> Bool { abs(aspect - stackedAspect) < 0.01 }

    static func screens(in window: CGRect) -> [CGRect] {
        let tv = CGRect(x: window.minX, y: window.minY, width: window.width, height: window.width * 9 / 16)
        let padWidth = window.width * gamePadScale
        let pad = CGRect(x: window.midX - padWidth / 2, y: tv.maxY, width: padWidth, height: padWidth * 9 / 16)
        return [tv, pad]
    }
}
