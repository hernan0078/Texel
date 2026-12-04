import SwiftUI
import UIKit
import ZIPFoundation

/// A controller skin in the `.deltaskin` format: a zip holding `info.json` and the images it names.
/// This reader covers the parts a touch skin needs: per-device, per-orientation images, button regions and the game screen's place.
struct DeltaSkin: Identifiable {
    /// Something a skin button can do besides pressing a game button.
    enum Action: String { case menu, quickSave, quickLoad, toggleFastForward, fastForward, rewind }

    enum Target {
        case buttons([RetroPad])
        case dpad
        case stick(Int)
        case action(Action)
    }

    struct Item {
        let frame: CGRect
        let hitFrame: CGRect
        let target: Target
        let thumbstick: Thumbstick?
    }

    struct Thumbstick {
        let image: URL
        let size: CGSize
    }

    struct DSScreen {
        let output: CGRect
        let input: CGRect
        var isTouchScreen: Bool { input.minY >= 192 }

        // Delta skins address a 256 × 384 stacked picture even when melonDS outputs side by side.
        func crop(sideBySide: Bool) -> CGRect {
            if sideBySide {
                let top = isTouchScreen ? 192.0 : 0
                return CGRect(x: ((isTouchScreen ? 256 : 0) + input.minX) / 512, y: (input.minY - top) / 192,
                              width: input.width / 512, height: input.height / 192)
            }
            return CGRect(x: input.minX / 256, y: input.minY / 384, width: input.width / 256, height: input.height / 384)
        }
    }

    struct Layout {
        let imageURL: URL
        let mappingSize: CGSize
        let items: [Item]
        /// Where the game picture goes, in mapping coordinates, when the skin says.
        let screenFrame: CGRect?
        let dsScreens: [DSScreen]
        let fullCanvas: Bool
        let translucent: Bool
    }

    let id: String
    let name: String
    let systems: [GameSystem]
    let folder: URL
    /// Keyed "device.display.orientation", for example "iphone.edgeToEdge.portrait".
    let layouts: [String: Layout]

    /// The best layout for this device and orientation, or nil when the skin has none for that orientation.
    func layout(landscape: Bool, duo: DuoSkinDisplay? = nil) -> Layout? {
        let orientation = landscape ? "landscape" : "portrait"
        if let duo {
            var displays = [duo.rawValue]
            if duo == .book || duo == .tabletop { displays.append("inner") }
            for display in displays + ["edgeToEdge", "standard"] {
                if let layout = layouts["iphoneDuo.\(display).\(orientation)"] { return layout }
            }
        }
        let devices = UIDevice.current.userInterfaceIdiom == .pad ? ["ipad", "iphone"] : ["iphone", "ipad"]
        for device in devices {
            for display in ["edgeToEdge", "standard", "splitView"] {
                if let layout = layouts["\(device).\(display).\(orientation)"] { return layout }
            }
        }
        return nil
    }

    var previewURL: URL? {
        (layout(landscape: false) ?? layout(landscape: true) ?? layouts.sorted { $0.key < $1.key }.first?.value)?.imageURL
    }

    // MARK: Reading

    private static func systems(for gameType: String) -> [GameSystem] {
        switch gameType.lowercased().split(separator: ".").last.map(String.init) ?? "" {
        case "gba": [.gba]
        case "gbc": [.gbc, .gb]
        case "gb": [.gb]
        case "nes": [.nes]
        case "snes": [.snes]
        case "n64": [.n64]
        case "ds", "nds": [.nds]
        case "ps1", "psx": [.ps1]
        case "genesis", "megadrive": [.genesis]
        default: []
        }
    }

    private static func rect(_ value: Any?) -> CGRect? {
        guard let d = value as? [String: Any],
              let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue,
              let w = (d["width"] as? NSNumber)?.doubleValue, let h = (d["height"] as? NSNumber)?.doubleValue else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func asset(_ name: String, in folder: URL) -> URL? {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        let file = root.appendingPathComponent(name).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/"), (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return file
    }

    private static func edges(_ value: Any?) -> UIEdgeInsets {
        let d = value as? [String: Any] ?? [:]
        func side(_ key: String) -> CGFloat { CGFloat((d[key] as? NSNumber)?.doubleValue ?? 0) }
        return UIEdgeInsets(top: side("top"), left: side("left"), bottom: side("bottom"), right: side("right"))
    }

    private static func target(for inputs: Any?, system: GameSystem?) -> Target? {
        if let map = inputs as? [String: String] {
            guard let up = map["up"]?.lowercased(), map["left"] != nil else { return nil }
            if up.contains("stick") { return .stick(up.contains("right") ? 1 : 0) }
            return .dpad
        }
        guard let names = inputs as? [String], let first = names.first else { return nil }
        if let action = Action(rawValue: first) { return .action(action) }
        let buttons = names.compactMap { name -> RetroPad? in
            if system == .n64 {
                let n64: [String: RetroPad] = ["a": .b, "b": .y, "z": .l2, "l": .select, "r": .r2,
                                               "cUp": .x, "cDown": .a, "cLeft": .l, "cRight": .r,
                                               "c-up": .x, "c-down": .a, "c-left": .l, "c-right": .r]
                if let button = n64[name] { return button }
            }
            if system == .genesis {
                let genesis: [String: RetroPad] = ["a": .y, "b": .b, "c": .a, "x": .l, "y": .x, "z": .r]
                if let button = genesis[name] { return button }
            }
            return switch name {
            case "a", "circle": .a
            case "b", "cross": .b
            case "x", "triangle": .x
            case "y", "square": .y
            case "l2": .l2
            case "r2": .r2
            case "l3": .l3
            case "r3": .r3
            case "l", "l1": .l
            case "r", "r1": .r
            case "start": .start
            case "select": .select
            case "up": .up
            case "down": .down
            case "left": .left
            case "right": .right
            default: nil
            }
        }
        return buttons.isEmpty ? nil : .buttons(buttons)
    }

    /// Reads an unpacked skin folder. Returns nil when `info.json` is missing or has no usable layout.
    static func load(folder: URL) -> DeltaSkin? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = info["name"] as? String,
              let gameType = info["gameTypeIdentifier"] as? String,
              let representations = info["representations"] as? [String: Any] else { return nil }

        var layouts: [String: Layout] = [:]
        for (device, displaysValue) in representations {
            for (display, orientationsValue) in displaysValue as? [String: Any] ?? [:] {
                for (orientation, value) in orientationsValue as? [String: Any] ?? [:] {
                    guard let layout = value as? [String: Any],
                          let assets = layout["assets"] as? [String: String],
                          let image = ["resizable", "large", "medium", "small"].lazy.compactMap({ assets[$0] }).compactMap({ asset($0, in: folder) }).first,
                          let size = rect(["x": 0, "y": 0].merging(layout["mappingSize"] as? [String: Any] ?? [:]) { $1 })?.size,
                          size.width > 0, size.height > 0 else { continue }
                    let shared = edges(layout["extendedEdges"])
                    let items = (layout["items"] as? [[String: Any]] ?? []).compactMap { item -> Item? in
                        guard let frame = rect(item["frame"]), let target = target(for: item["inputs"], system: systems(for: gameType).first) else { return nil }
                        // Extended edges enlarge the touch area beyond the drawn button.
                        var extra = shared
                        let own = item["extendedEdges"] as? [String: Any] ?? [:]
                        if let v = (own["top"] as? NSNumber)?.doubleValue { extra.top = v }
                        if let v = (own["bottom"] as? NSNumber)?.doubleValue { extra.bottom = v }
                        if let v = (own["left"] as? NSNumber)?.doubleValue { extra.left = v }
                        if let v = (own["right"] as? NSNumber)?.doubleValue { extra.right = v }
                        let grown = CGRect(
                            x: frame.minX - extra.left, y: frame.minY - extra.top,
                            width: frame.width + extra.left + extra.right, height: frame.height + extra.top + extra.bottom)
                        let cap = (item["thumbstick"] as? [String: Any]).flatMap { spec -> Thumbstick? in
                            guard let name = spec["name"] as? String, let url = asset(name, in: folder),
                                  let w = spec["width"] as? CGFloat, let h = spec["height"] as? CGFloat, w > 0, h > 0 else { return nil }
                            return Thumbstick(image: url, size: CGSize(width: w, height: h))
                        }
                        return Item(frame: frame, hitFrame: grown, target: target, thumbstick: cap)
                    }
                    let screens = layout["screens"] as? [[String: Any]] ?? []
                    let screen = rect(layout["gameScreenFrame"]) ?? screens.first.flatMap { rect($0["outputFrame"]) }
                    let dsScreens: [DSScreen] = systems(for: gameType).contains(.nds) ? screens.compactMap { item in
                        guard let input = rect(item["inputFrame"]), let output = rect(item["outputFrame"]),
                              !input.isEmpty, !output.isEmpty,
                              CGRect(x: 0, y: input.minY >= 192 ? 192 : 0, width: 256, height: 192).contains(input)
                        else { return nil }
                        return DSScreen(output: output, input: input)
                    } : []
                    layouts["\(device).\(display).\(orientation)"] = Layout(
                        imageURL: image, mappingSize: size, items: items,
                        screenFrame: screen, dsScreens: dsScreens, fullCanvas: device == "iphoneDuo",
                        translucent: layout["translucent"] as? Bool ?? false)
                }
            }
        }
        guard !layouts.isEmpty else { return nil }
        return DeltaSkin(
            id: folder.lastPathComponent, name: name, systems: systems(for: gameType), folder: folder, layouts: layouts)
    }

    // MARK: Images

    private static let imageCache = NSCache<NSURL, UIImage>()

    /// Loads a skin image. PDFs are drawn at three times their page size so they stay sharp.
    static func image(at url: URL) -> UIImage? {
        if let cached = imageCache.object(forKey: url as NSURL) { return cached }
        var image: UIImage?
        if url.pathExtension.lowercased() == "pdf" {
            if let document = CGPDFDocument(url as CFURL), let page = document.page(at: 1) {
                let box = page.getBoxRect(.mediaBox)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 3
                image = UIGraphicsImageRenderer(size: box.size, format: format).image { context in
                    context.cgContext.translateBy(x: 0, y: box.height)
                    context.cgContext.scaleBy(x: 1, y: -1)
                    context.cgContext.drawPDFPage(page)
                }
            }
        } else {
            image = UIImage(contentsOfFile: url.path)
        }
        if let image { imageCache.setObject(image, forKey: url as NSURL) }
        return image
    }
}

/// Lays out the game picture and an imported skin together, and turns touches on the skin's regions into input.
struct DeltaSkinPlayArea: View {
    let session: EmulatorSession
    let layout: DeltaSkin.Layout
    let size: CGSize
    let onAction: (DeltaSkin.Action, Bool) -> Void
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let landscape = size.width > size.height
        // The skin image keeps its proportions: full width in portrait (pinned to the bottom), fitted in landscape.
        let scale = landscape || layout.fullCanvas
            ? min(size.width / layout.mappingSize.width, size.height / layout.mappingSize.height)
            : size.width / layout.mappingSize.width
        let skinSize = CGSize(width: layout.mappingSize.width * scale, height: layout.mappingSize.height * scale)
        let origin = CGPoint(x: (size.width - skinSize.width) / 2, y: landscape || layout.fullCanvas ? (size.height - skinSize.height) / 2 : size.height - skinSize.height)

        // The picture goes where the skin says; otherwise above the skin in portrait and behind it in landscape.
        let screenArea: CGRect = {
            if let frame = layout.screenFrame {
                return CGRect(x: origin.x + frame.minX * scale, y: origin.y + frame.minY * scale, width: frame.width * scale, height: frame.height * scale)
            }
            if landscape { return CGRect(origin: .zero, size: size) }
            return CGRect(x: 0, y: 0, width: size.width, height: max(origin.y, 1))
        }()
        let splitDSScreens = ExternalGameDisplay.shared.splitsDSScreens(for: session)
        ZStack(alignment: .topLeading) {
            if layout.dsScreens.count == 2 {
                ForEach(Array(layout.dsScreens.enumerated()), id: \.offset) { index, screen in
                    if !splitDSScreens || screen.isTouchScreen {
                        let area = CGRect(x: origin.x + screen.output.minX * scale, y: origin.y + screen.output.minY * scale,
                                          width: screen.output.width * scale, height: screen.output.height * scale)
                        picture(in: area, crop: screen.crop(sideBySide: session.dsScreensSideBySide),
                                secondary: index == 1, acceptsTouch: screen.isTouchScreen,
                                name: screen.isTouchScreen ? "DS touch screen" : "DS top screen")
                    }
                }
            } else if splitDSScreens {
                DSSingleScreen(session: session, panel: .touch)
                    .frame(width: screenArea.width, height: screenArea.height)
                    .position(x: screenArea.midX, y: screenArea.midY)
            } else {
                picture(in: screenArea)
            }

            if let image = DeltaSkin.image(at: layout.imageURL) {
                Image(uiImage: image)
                    .resizable()
                    .frame(width: skinSize.width, height: skinSize.height)
                    .opacity(layout.translucent || (landscape && layout.screenFrame == nil) ? 0.7 : 1)
                    .offset(x: origin.x, y: origin.y)
                    .allowsHitTesting(false)
            }

            ForEach(Array(layout.items.enumerated()), id: \.offset) { _, item in
                region(item, scale: scale)
                    .frame(width: item.hitFrame.width * scale, height: item.hitFrame.height * scale)
                    .offset(x: origin.x + item.hitFrame.minX * scale, y: origin.y + item.hitFrame.minY * scale)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func picture(in area: CGRect, crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                         secondary: Bool = false, acceptsTouch: Bool? = nil, name: String? = nil) -> some View {
        let width = session.frameSize.width * crop.width, height = session.frameSize.height * crop.height
        let fit = min(area.width / width, area.height / height)
        return GameScreenView(session: session, crop: crop, secondary: secondary, acceptsTouch: acceptsTouch, screenName: name)
            .frame(width: width * fit, height: height * fit)
            .position(x: area.midX, y: area.midY)
    }

    @ViewBuilder
    private func region(_ item: DeltaSkin.Item, scale: CGFloat) -> some View {
        let relative = item.frame.offsetBy(dx: -item.hitFrame.minX, dy: -item.hitFrame.minY)
            .applying(CGAffineTransform(scaleX: scale, y: scale))
        switch item.target {
        case .dpad:
            SkinDPad(input: session.input, invisible: true, authoredFrame: relative)
        case .stick(let index):
            SkinStick(input: session.input, index: index, color: .clear, size: min(relative.width, relative.height), invisible: true,
                      artwork: item.thumbstick.flatMap { DeltaSkin.image(at: $0.image) },
                      artworkSize: item.thumbstick.map { CGSize(width: $0.size.width * scale, height: $0.size.height * scale) },
                      hitSize: CGSize(width: item.hitFrame.width * scale, height: item.hitFrame.height * scale),
                      restOffset: CGSize(width: (item.frame.midX - item.hitFrame.midX) * scale, height: (item.frame.midY - item.hitFrame.midY) * scale))
        case .buttons(let buttons):
            HoldRegion { pressed in buttons.forEach { session.input.setTouch($0, pressed: pressed) } }
        case .action(let action):
            HoldRegion { pressed in onAction(action, pressed) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(action == .menu ? "Game menu" : action.rawValue)
                .accessibilityIdentifier("delta." + action.rawValue)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onAction(action, true); onAction(action, false) }
        }
    }
}

/// Imported artwork stays visible through a brief contact highlight.
private struct HoldRegion: View {
    let onChange: (Bool) -> Void
    @State private var pressed = false

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(.black.opacity(pressed ? 0.26 : 0))
            .overlay {
                PadContact { _, _ in
                    guard !pressed else { return }
                    pressed = true
                    PadHaptics.press()
                    onChange(true)
                } finish: { cancelled in
                    pressed = false
                    onChange(false)
                    if !cancelled { PadHaptics.release() }
                }
            }
    }
}
