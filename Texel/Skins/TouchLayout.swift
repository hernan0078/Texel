import Observation
import SwiftUI

/// The parts of the on-screen pad that can be moved and resized on their own.
enum PadGroup: String, CaseIterable, Codable {
    case dpad, faces, leftShoulders, rightShoulders, keys, leftStick, rightStick

    var title: String {
        switch self {
        case .dpad: "D-pad"
        case .faces: "Buttons"
        case .leftShoulders: "Left shoulder"
        case .rightShoulders: "Right shoulder"
        case .keys: "Start and Select"
        case .leftStick: "Left stick"
        case .rightStick: "Right stick"
        }
    }
}

/// Where the player put each part of the pad, separately for portrait and landscape.
struct TouchLayout: Codable, Equatable {
    struct CornerMask: OptionSet, Codable, Equatable, Hashable {
        let rawValue: Int

        static let topLeading = CornerMask(rawValue: 1 << 0)
        static let topTrailing = CornerMask(rawValue: 1 << 1)
        static let bottomLeading = CornerMask(rawValue: 1 << 2)
        static let bottomTrailing = CornerMask(rawValue: 1 << 3)
        static let all: CornerMask = [.topLeading, .topTrailing, .bottomLeading, .bottomTrailing]

        func radii(for radius: CGFloat) -> RectangleCornerRadii {
            RectangleCornerRadii(
                topLeading: contains(.topLeading) ? radius : 0,
                bottomLeading: contains(.bottomLeading) ? radius : 0,
                bottomTrailing: contains(.bottomTrailing) ? radius : 0,
                topTrailing: contains(.topTrailing) ? radius : 0
            )
        }

        func path(in rect: CGRect, normalizedRadius: CGFloat) -> Path {
            let clamped = min(0.5, max(0, normalizedRadius))
            let radius = min(rect.width, rect.height) * clamped
            return UnevenRoundedRectangle(cornerRadii: radii(for: radius), style: .continuous).path(in: rect)
        }
    }

    struct Placement: Codable, Equatable {
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        var scale: CGFloat = 1
        var opacity: Double? = nil
        var locked: Bool = false
        var label: String? = nil
        var roundedCorners: CornerMask? = nil
        var cornerRadius: CGFloat? = nil

        init(
            dx: CGFloat = 0,
            dy: CGFloat = 0,
            scale: CGFloat = 1,
            opacity: Double? = nil,
            locked: Bool = false,
            label: String? = nil,
            roundedCorners: CornerMask? = nil,
            cornerRadius: CGFloat? = nil
        ) {
            self.dx = dx
            self.dy = dy
            self.scale = scale
            self.opacity = opacity
            self.locked = locked
            self.label = label
            self.roundedCorners = roundedCorners
            self.cornerRadius = cornerRadius
        }

        enum CodingKeys: String, CodingKey {
            case dx, dy, scale, opacity, locked, label, roundedCorners, cornerRadius
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            dx = try container.decodeIfPresent(CGFloat.self, forKey: .dx) ?? 0
            dy = try container.decodeIfPresent(CGFloat.self, forKey: .dy) ?? 0
            scale = try container.decodeIfPresent(CGFloat.self, forKey: .scale) ?? 1
            opacity = try container.decodeIfPresent(Double.self, forKey: .opacity)
            locked = try container.decodeIfPresent(Bool.self, forKey: .locked) ?? false
            label = try container.decodeIfPresent(String.self, forKey: .label)
            roundedCorners = try container.decodeIfPresent(CornerMask.self, forKey: .roundedCorners)
            cornerRadius = try container.decodeIfPresent(CGFloat.self, forKey: .cornerRadius)
        }
    }

    struct CustomButton: Identifiable, Codable, Equatable, Hashable {
        var id: String
        var label: String
        /// `RetroPad.rawValue` values pressed together when this button is held.
        var buttons: [Int]

        init(id: String = "custom:" + UUID().uuidString, label: String, buttons: [RetroPad]) {
            self.id = id
            self.label = label
            self.buttons = buttons.map { Int($0.rawValue) }
        }

        var retroPads: [RetroPad] {
            buttons.compactMap { RetroPad(rawValue: UInt32($0)) }
        }
    }

    var portrait: [String: Placement] = [:]
    var landscape: [String: Placement] = [:]
    var portraitScreenScale: CGFloat? = nil
    var landscapeScreenScale: CGFloat? = nil
    /// Full-screen overlay: how far the player moved the game picture up (negative) or down, in points. Clamped where
    /// it is drawn so the picture always stays wholly on screen.
    var portraitScreenOffset: CGFloat? = nil
    var landscapeScreenOffset: CGFloat? = nil
    var customButtons: [CustomButton] = []
    /// Full-screen overlay: a colour of its own for a button (by control id, as "RRGGBB"), in both orientations. A
    /// button without one takes the overlay's overall tint.
    var colors: [String: String] = [:]
    /// Full-screen overlay: whether the face buttons move as one set (true) or one by one (false). Nil keeps the look's
    /// own way: together on the console's plate, apart as glass.
    var faceButtonsTogether: Bool? = nil

    init(
        portrait: [String: Placement] = [:],
        landscape: [String: Placement] = [:],
        portraitScreenScale: CGFloat? = nil,
        landscapeScreenScale: CGFloat? = nil,
        customButtons: [CustomButton] = []
    ) {
        self.portrait = portrait
        self.landscape = landscape
        self.portraitScreenScale = portraitScreenScale
        self.landscapeScreenScale = landscapeScreenScale
        self.customButtons = customButtons
    }

    enum CodingKeys: String, CodingKey {
        case portrait, landscape, portraitScreenScale, landscapeScreenScale, portraitScreenOffset, landscapeScreenOffset, customButtons, colors, faceButtonsTogether
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        portrait = try container.decodeIfPresent([String: Placement].self, forKey: .portrait) ?? [:]
        landscape = try container.decodeIfPresent([String: Placement].self, forKey: .landscape) ?? [:]
        portraitScreenScale = try container.decodeIfPresent(CGFloat.self, forKey: .portraitScreenScale)
        landscapeScreenScale = try container.decodeIfPresent(CGFloat.self, forKey: .landscapeScreenScale)
        portraitScreenOffset = try container.decodeIfPresent(CGFloat.self, forKey: .portraitScreenOffset)
        landscapeScreenOffset = try container.decodeIfPresent(CGFloat.self, forKey: .landscapeScreenOffset)
        customButtons = try container.decodeIfPresent([CustomButton].self, forKey: .customButtons) ?? []
        colors = try container.decodeIfPresent([String: String].self, forKey: .colors) ?? [:]
        faceButtonsTogether = try container.decodeIfPresent(Bool.self, forKey: .faceButtonsTogether)
    }

    var isEmpty: Bool {
        portrait.isEmpty && landscape.isEmpty
            && portraitScreenScale == nil && landscapeScreenScale == nil
            && portraitScreenOffset == nil && landscapeScreenOffset == nil
            && customButtons.isEmpty && colors.isEmpty && faceButtonsTogether == nil
    }

    /// The button's own colour on the full-screen overlay, if it has one.
    func color(id: String) -> Color? {
        guard let hex = colors[id], let value = UInt32(hex, radix: 16) else { return nil }
        return Color(hex: value)
    }

    /// Gives the button a colour of its own, or (nil) returns it to the overlay's overall tint.
    mutating func setColor(_ color: Color?, id: String) {
        guard let color else { colors.removeValue(forKey: id); return }
        let c = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 255).rounded()) }
        colors[id] = String(format: "%02X%02X%02X", byte(r), byte(g), byte(b))
    }

    func placement(_ group: PadGroup, landscape isLandscape: Bool) -> Placement {
        placement(id: group.rawValue, landscape: isLandscape)
    }

    mutating func set(_ placement: Placement, for group: PadGroup, landscape isLandscape: Bool) {
        set(placement, id: group.rawValue, landscape: isLandscape)
    }

    func placement(id: String, landscape isLandscape: Bool) -> Placement {
        (isLandscape ? landscape : portrait)[id] ?? Placement()
    }

    mutating func set(_ placement: Placement, id: String, landscape isLandscape: Bool) {
        if isLandscape { landscape[id] = placement } else { portrait[id] = placement }
    }

    func screenScale(landscape isLandscape: Bool) -> CGFloat {
        let value = isLandscape ? landscapeScreenScale : portraitScreenScale
        return min(1.6, max(0.45, value ?? 1))
    }

    mutating func setScreenScale(_ scale: CGFloat, landscape isLandscape: Bool) {
        let clamped = min(1.6, max(0.45, scale))
        let stored: CGFloat? = abs(clamped - 1) < 0.01 ? nil : clamped
        if isLandscape { landscapeScreenScale = stored } else { portraitScreenScale = stored }
    }

    func screenOffset(landscape isLandscape: Bool) -> CGFloat {
        (isLandscape ? landscapeScreenOffset : portraitScreenOffset) ?? 0
    }

    mutating func setScreenOffset(_ offset: CGFloat, landscape isLandscape: Bool) {
        let stored: CGFloat? = abs(offset) < 0.5 ? nil : offset
        if isLandscape { landscapeScreenOffset = stored } else { portraitScreenOffset = stored }
    }

    mutating func addCustomButton(_ button: CustomButton) {
        customButtons.append(button)
    }

    mutating func removeCustomButton(id: String) {
        customButtons.removeAll { $0.id == id }
        colors.removeValue(forKey: id)
        portrait.removeValue(forKey: id)
        landscape.removeValue(forKey: id)
    }

    mutating func reset(landscape isLandscape: Bool) {
        if isLandscape {
            landscape = [:]
            landscapeScreenScale = nil
            landscapeScreenOffset = nil
        } else {
            portrait = [:]
            portraitScreenScale = nil
            portraitScreenOffset = nil
        }
    }

    mutating func resetDefaults(landscape isLandscape: Bool, removeCustomButtons: Bool = false) {
        reset(landscape: isLandscape)
        if removeCustomButtons { customButtons = [] }
    }
}

/// Saved pad layouts: one per console, and with Texel Pro one per game that replaces the console's.
@Observable
final class TouchLayoutStore {
    private var layouts: [String: TouchLayout] = [:]

    @ObservationIgnored private let file: URL

    init(file: URL? = nil) {
        if let file {
            self.file = file
        } else {
            let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.file = folder.appendingPathComponent("touch-layouts.json")
        }
        if let data = try? Data(contentsOf: self.file), let saved = try? JSONDecoder().decode([String: TouchLayout].self, from: data) {
            layouts = saved
        }
    }

    private static func key(_ system: GameSystem) -> String { "system:" + system.rawValue }
    private static func key(_ game: Game) -> String { "game:" + game.id.uuidString }

    func hasOwnLayout(_ game: Game) -> Bool { layouts[Self.key(game)] != nil }

    /// The layout in force for this game: its own when Pro, otherwise the console's.
    func layout(for game: Game, isPro: Bool, overlay: Bool = false) -> TouchLayout {
        if overlay { return layouts["overlay:" + Self.key(game.system)] ?? TouchLayout() }
        return (isPro ? layouts[Self.key(game)] : nil) ?? layouts[Self.key(game.system)] ?? TouchLayout()
    }

    /// Saves for every game on the console, or for this game alone.
    func save(_ layout: TouchLayout, for game: Game, thisGameOnly: Bool, overlay: Bool = false) {
        let key = overlay ? "overlay:" + Self.key(game.system) : (thisGameOnly ? Self.key(game) : Self.key(game.system))
        layouts[key] = layout.isEmpty ? nil : layout
        if let data = try? JSONEncoder().encode(layouts) { try? data.write(to: file, options: .atomic) }
    }

    func removeOwnLayout(_ game: Game) {
        layouts[Self.key(game)] = nil
        if let data = try? JSONEncoder().encode(layouts) { try? data.write(to: file, options: .atomic) }
    }
}

/// Places one part of the pad where the layout says, and lets it be dragged while editing.
struct MovablePadGroup: ViewModifier {
    let group: PadGroup
    let layout: TouchLayout
    let landscape: Bool
    /// Non-nil while editing: the selected group and a way to change the layout.
    let editor: PadLayoutEditor?

    @State private var dragStart: TouchLayout.Placement?

    func body(content: Content) -> some View {
        let placement = layout.placement(group, landscape: landscape)
        let selected = editor?.selection.wrappedValue == group
        content
            .allowsHitTesting(editor == nil)
            .overlay {
                if editor != nil {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(selected ? Theme.v : .white.opacity(0.6), style: StrokeStyle(lineWidth: selected ? 3 : 1.5, dash: [6, 5]))
                        .background(Color.white.opacity(selected ? 0.12 : 0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding(-6)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                                .onChanged { value in
                                    guard let editor else { return }
                                    editor.selection.wrappedValue = group
                                    let start = dragStart ?? placement
                                    dragStart = start
                                    var moved = start
                                    moved.dx = start.dx + value.translation.width
                                    moved.dy = start.dy + value.translation.height
                                    editor.change(group, moved)
                                }
                                .onEnded { _ in dragStart = nil }
                        )
                        .accessibilityLabel("\(group.title). Drag to move.")
                }
            }
            .scaleEffect(placement.scale)
            .offset(x: placement.dx, y: placement.dy)
    }
}

struct PadLayoutEditor {
    let selection: Binding<PadGroup?>
    let change: (PadGroup, TouchLayout.Placement) -> Void
}
