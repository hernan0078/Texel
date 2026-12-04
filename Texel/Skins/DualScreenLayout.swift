import SwiftUI

enum DualScreenLayout: String, CaseIterable, Identifiable {
    case largeRight, sideBySide
    /// 3DS only, after ZETA: the large top screen with the touch screen at its top right, two thirds as tall, so the
    /// buttons fit under it.
    case touchTopRight
    var id: Self { self }
    var name: String {
        switch self {
        case .largeRight: "Large top screen"
        case .sideBySide: "Equal side by side"
        case .touchTopRight: "Touch screen at top right"
        }
    }
    /// Texel's name for the arrangement, handed to the 3DS core as its layout (see `LibretroHost.Options`).
    var azaharOption: String {
        switch self {
        case .largeRight: "large_screen"
        case .sideBySide: "side_by_side"
        case .touchTopRight: Self.touchTopRightOption
        }
    }
    static let touchTopRightOption = "large_screen_top_right"
    /// How many times larger the top screen is than the touch screen in the core's Large Screen layout.
    var largeScreenProportion: CGFloat { self == .touchTopRight ? 1.5 : 2 }

    /// The arrangements a console offers: the top-right touch screen is the 3DS core's own layout.
    static func choices(for system: GameSystem) -> [DualScreenLayout] {
        system == .n3ds ? [.touchTopRight, .largeRight, .sideBySide] : [.largeRight, .sideBySide]
    }

    /// Top and touch screens in melonDS's unscaled output, using a top-left origin.
    static func dsSourceCrop(_ index: Int, sideBySide: Bool) -> CGRect {
        let offset = CGFloat(index) * 0.5
        return sideBySide ? CGRect(x: offset, y: 0, width: 0.5, height: 1)
            : CGRect(x: 0, y: offset, width: 1, height: 0.5)
    }

    /// Space between the two DS screens in landscape, as a fraction of their height. A skin fills it with shell.
    static let dsGap: CGFloat = 0.085

    func aspect(system: GameSystem, landscape: Bool) -> CGFloat {
        let top: CGFloat = system == .n3ds ? 400 / 240 : 4 / 3
        let lower: CGFloat = 4 / 3
        if !landscape { return top / 2 }
        return top + lower * (self == .sideBySide ? 1 : 1 / largeScreenProportion) + (system == .nds ? Self.dsGap : 0)
    }

    /// The DS opened flat, on a squarer screen (the open iPhone Duo, an iPad): the top screen above, the touch screen
    /// below the hinge. On its side both screens are the same size; held upright the top screen spans the width and the
    /// touch screen sits between the controls under it. The gap is the hinge, as a fraction of the top screen's height.
    static func openParts(upright: Bool) -> (touch: CGFloat, gap: CGFloat) {
        upright ? (0.5143, 100 / 420) : (1, 90 / 240)
    }

    static func openAspect(upright: Bool) -> CGFloat {
        let parts = openParts(upright: upright)
        return 1 / (0.75 * (1 + parts.gap) + 0.75 * parts.touch)
    }

    /// The top screen across the top of `size`, the touch screen centred along its bottom; whatever is left between
    /// them is the hinge.
    static func openScreens(in size: CGSize, upright: Bool) -> [CGRect] {
        let parts = openParts(upright: upright)
        let top = CGRect(x: 0, y: 0, width: size.width, height: size.width * 0.75)
        let width = size.width * parts.touch
        let touch = CGRect(x: (size.width - width) / 2, y: size.height - width * 0.75, width: width, height: width * 0.75)
        return [top, touch]
    }

    /// Independent output rectangles for melonDS. Both source screens retain their native aspect.
    func dsScreens(in size: CGSize, landscape: Bool) -> [CGRect] {
        let box = CGRect(origin: .zero, size: size).fitting(aspect: aspect(system: .nds, landscape: landscape))
        if landscape {
            let width = box.height * 4 / 3
            let gap = box.height * Self.dsGap
            let bottom = CGRect(x: box.minX + width + gap, y: box.minY, width: box.width - width - gap, height: box.height).fitting(aspect: 4 / 3)
            return [CGRect(x: box.minX, y: box.minY, width: width, height: box.height), bottom]
        }
        let top = CGRect(x: box.minX, y: box.minY, width: box.width, height: box.height / 2)
        return [top, top.offsetBy(dx: 0, dy: top.height)]
    }

    /// Where Azahar's own compositor puts the two 3DS screens: large screen with the small one at the bottom right
    /// (twice the scale), side by side at equal height, or stacked with the narrower lower screen centred.
    func threeDSScreens(in size: CGSize, landscape: Bool) -> [CGRect] {
        let box = CGRect(origin: .zero, size: size).fitting(aspect: aspect(system: .n3ds, landscape: landscape))
        let unit = landscape ? box.height / 240 : box.width / 400
        if !landscape {
            let top = CGRect(x: box.minX, y: box.minY, width: 400 * unit, height: 240 * unit)
            return [top, CGRect(x: box.midX - 160 * unit, y: top.maxY, width: 320 * unit, height: 240 * unit)]
        }
        let top = CGRect(x: box.minX, y: box.minY, width: 400 * unit, height: box.height)
        let scale: CGFloat = self == .sideBySide ? 1 : 1 / largeScreenProportion
        let small = CGSize(width: 320 * unit * scale, height: 240 * unit * scale)
        return [top, CGRect(x: top.maxX, y: self == .touchTopRight ? box.minY : box.maxY - small.height, width: small.width, height: small.height)]
    }

    func screens(system: GameSystem, in size: CGSize, landscape: Bool) -> [CGRect] {
        system == .n3ds ? threeDSScreens(in: size, landscape: landscape) : dsScreens(in: size, landscape: landscape)
    }

    /// Layout ids for the two DS screens when the player moves them in the full-screen overlay editor.
    static let screenIDs = ["screen.top", "screen.touch"]

    /// A screen's frame after the player's move and resize: it keeps its shape, never turns, and stays wholly on the
    /// device, shrinking if it would not fit.
    static func place(_ frame: CGRect, _ p: TouchLayout.Placement, in bounds: CGSize) -> CGRect {
        guard frame.width > 0, frame.height > 0 else { return frame }
        let scale = min(max(p.scale, 0.3), bounds.width / frame.width, bounds.height / frame.height)
        let size = CGSize(width: frame.width * scale, height: frame.height * scale)
        let cx = min(max(frame.midX + p.dx, size.width / 2), bounds.width - size.width / 2)
        let cy = min(max(frame.midY + p.dy, size.height / 2), bounds.height - size.height / 2)
        return CGRect(x: cx - size.width / 2, y: cy - size.height / 2, width: size.width, height: size.height)
    }

    /// The arrangement whose combined picture has this shape.
    static func matching(aspect: CGFloat, system: GameSystem) -> DualScreenLayout {
        choices(for: system).min { abs($0.aspect(system: system, landscape: true) - aspect) < abs($1.aspect(system: system, landscape: true) - aspect) } ?? .largeRight
    }
}

/// Brain Age, Hotel Dusk and a few other DS games are played with the handheld on its side, held like a book. They
/// draw their pictures a quarter turn round, so Texel turns each screen back and sets the two side by side.
enum DSBook: String, Codable, CaseIterable {
    /// For the right hand: the touch screen on the right, the top screen on the left (the DS turned counter-clockwise).
    case touchRight
    /// For the left hand: the touch screen on the left (the DS turned clockwise).
    case touchLeft

    var title: String {
        switch self {
        case .touchRight: "Touch screen on the right"
        case .touchLeft: "Touch screen on the left"
        }
    }

    /// How far each screen turns, clockwise.
    var degrees: Double { self == .touchRight ? -90 : 90 }

    /// The DS screen on the left page (0 is the top screen, 1 the touch screen) and on the right.
    var sources: [Int] { self == .touchRight ? [0, 1] : [1, 0] }

    /// Space between the pages, as a fraction of a page's height: the DS hinge.
    static let gap: CGFloat = 0.08

    /// Two upright 3:4 pages with the hinge between them.
    static let aspect: CGFloat = 0.75 * 2 + gap

    /// The two pages side by side in `size`, as large as they fit.
    static func pages(in size: CGSize) -> [CGRect] {
        let box = CGRect(origin: .zero, size: size).fitting(aspect: aspect)
        let width = box.height * 0.75
        return [CGRect(x: box.minX, y: box.minY, width: width, height: box.height),
                CGRect(x: box.maxX - width, y: box.minY, width: width, height: box.height)]
    }
}

/// The DS on its side: each screen turned a quarter and fitted upright in its page. Touches on the turned touch
/// screen reach the game in the screen's own coordinates, because UIKit reports them in the turned view's space.
struct DSBookPair: View {
    let session: EmulatorSession
    let book: DSBook
    let size: CGSize
    /// The left and right pages; nil puts them side by side in `size`.
    var pages: [CGRect]?

    var body: some View {
        let frames = pages ?? DSBook.pages(in: size)
        ZStack(alignment: .topLeading) {
            ForEach(0..<2, id: \.self) { index in
                let source = book.sources[index]
                let box = frames[index].fitting(aspect: 0.75)
                GameScreenView(session: session, crop: DualScreenLayout.dsSourceCrop(source, sideBySide: session.dsScreensSideBySide),
                               secondary: source == 1, acceptsTouch: source == 1,
                               screenName: source == 1 ? "DS touch screen" : "DS top screen")
                    .frame(width: box.height, height: box.width)
                    .rotationEffect(.degrees(book.degrees))
                    // Without the clip, on the iPhone Duo the turned picture showed white instead of the game.
                    .frame(width: box.width, height: box.height)
                    .clipped()
                    .position(x: box.midX, y: box.midY)
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

/// Where the turned DS skin's two screens land, reported in the `space` coordinate space (after the turn) so the
/// pictures can be drawn over the skin with `DSBookPair`. Drawn inside the turned skin, the pictures showed black or
/// white on the iPhone Duo.
struct DSScreenSlots: View {
    let size: CGSize
    let layout: DualScreenLayout
    /// The DS opened flat, upright (the open Duo); nil uses the usual stacked screens.
    let open: Bool?
    let space: String
    /// The top screen's frame, then the touch screen's.
    let report: ([CGRect]) -> Void
    @State private var frames: [Int: CGRect] = [:]

    var body: some View {
        let base = open.map { DualScreenLayout.openScreens(in: size, upright: $0) } ?? layout.dsScreens(in: size, landscape: false)
        ZStack(alignment: .topLeading) {
            ForEach(0..<2, id: \.self) { index in
                Color.clear
                    .frame(width: base[index].width, height: base[index].height)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { frame in
                        frames[index] = frame
                        if let top = frames[0], let touch = frames[1] { report([top, touch]) }
                    }
                    .position(x: base[index].midX, y: base[index].midY)
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

struct DSSingleScreen: View {
    enum Panel: String {
        case top = "DS top screen", touch = "DS touch screen", topOnTV = "DS top screen on TV"
    }

    let session: EmulatorSession
    let panel: Panel

    var body: some View {
        let isTouchScreen = panel == .touch
        let crop = DualScreenLayout.dsSourceCrop(isTouchScreen ? 1 : 0, sideBySide: session.dsScreensSideBySide)
        GameScreenView(session: session, crop: crop, secondary: isTouchScreen, external: panel == .topOnTV,
                       acceptsTouch: isTouchScreen, screenName: panel.rawValue)
            .aspectRatio(4.0 / 3, contentMode: .fit)
    }
}

struct DSScreenPair: View {
    let session: EmulatorSession
    let size: CGSize
    let layout: DualScreenLayout
    let landscape: Bool
    /// Where the player moved each screen in the full-screen overlay; nil keeps the arrangement as it is.
    var placements: TouchLayout?
    /// The DS opened flat (see `openScreens`): upright or on its side. Nil uses the arrangement.
    var open: Bool?
    /// The touch screen takes the top screen's place (above, or on the left) and the top screen the touch screen's.
    var swapped = false

    var body: some View {
        let base = open.map { DualScreenLayout.openScreens(in: size, upright: $0) } ?? layout.dsScreens(in: size, landscape: landscape)
        let frames = placements.map { saved in
            base.enumerated().map { index, frame in
                DualScreenLayout.place(frame, saved.placement(id: DualScreenLayout.screenIDs[index], landscape: landscape), in: size)
            }
        } ?? base
        ZStack(alignment: .topLeading) {
            ForEach(0..<2, id: \.self) { index in
                let frame = frames[index]
                let source = swapped ? 1 - index : index
                let crop = DualScreenLayout.dsSourceCrop(source, sideBySide: session.dsScreensSideBySide)
                GameScreenView(session: session, crop: crop, secondary: source == 1, acceptsTouch: source == 1,
                               screenName: source == 1 ? "DS touch screen" : "DS top screen")
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

struct DualScreenPicker: View {
    let system: GameSystem
    @Environment(SkinStore.self) private var skins
    var body: some View {
        Picker(system.name + " landscape", selection: Binding(get: { skins.screenLayout(for: system) },
                                                               set: { skins.setScreenLayout($0, for: system) })) {
            ForEach(DualScreenLayout.choices(for: system)) { layout in Text(layout.name.localized).tag(layout) }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("dual.layout")
    }
}
