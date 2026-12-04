import CryptoKit
import Foundation
import UIKit

/// App Store screenshot mode, debug builds only. Launch with `-screenshotMode` and Texel shows a separate library
/// made from a folder of prepared pictures: invented titles, their covers, and stills that play as the game picture.
/// Everything around the picture (skins, overlay, glow, rewind, translation) is the real app.
/// The player's own library, saves and cloud folder are not touched. See `Tools/screenshots/README.md`.
enum ScreenshotMode {
    #if DEBUG
    static let isOn = ProcessInfo.processInfo.arguments.contains("-screenshotMode")
    #else
    static let isOn = false
    #endif
}

#if DEBUG
extension ScreenshotMode {
    /// The library kept for screenshots: its own index and game folders, apart from the player's.
    static var documents: URL { URL.documentsDirectory.appendingPathComponent("ScreenshotLibrary", isDirectory: true) }
    static var support: URL { URL.applicationSupportDirectory.appendingPathComponent("ScreenshotLibrary", isDirectory: true) }

    /// Where the pictures and `screenshots.json` are. `-screenshotArt <folder>` names it (in the simulator this can be
    /// a folder on the Mac); otherwise it is Documents/ScreenshotArt, which the Files app shows under Texel.
    static var artFolder: URL {
        let arguments = ProcessInfo.processInfo.arguments
        if let at = arguments.firstIndex(of: "-screenshotArt"), at + 1 < arguments.count {
            return URL(fileURLWithPath: (arguments[at + 1] as NSString).expandingTildeInPath, isDirectory: true)
        }
        return URL.documentsDirectory.appendingPathComponent("ScreenshotArt", isDirectory: true)
    }

    struct Manifest: Codable {
        var games: [Entry]
    }

    struct Entry: Codable {
        var title: String
        /// A `GameSystem` raw value: nes, snes, gba, ps2, wii, nds, psp, nintendoSwitch…
        var system: String
        /// Pictures shown as the game, in order. A missing file is replaced by a labelled placeholder.
        var frames: [String]?
        var cover: String?
        /// Landscape art for wide tiles; the first frame when absent.
        var wide: String?
        /// The picture's size in console pixels, and the shape it is shown at. Defaults come from the console.
        var width: Int?
        var height: Int?
        var aspect: Double?
        /// Colour steps per channel after scaling down, for the banded colour of old consoles. 0 leaves colours alone.
        var colorLevels: Int?
        /// Seconds each frame stays up before the next. 0 stays on the first frame.
        var hold: Double?
        var favorite: Bool?
        var playedDaysAgo: Int?
        var sizeMB: Double?
        /// Per-game settings to have ready: on-screen text translation, and the DS top screen sent to the TV.
        var translate: Bool?
        var topScreenOnTV: Bool?
    }

    /// `-screenshotTV` lays the player out as it is with a TV connected (the simulator has none to connect).
    static let pretendsTV = isOn && ProcessInfo.processInfo.arguments.contains("-screenshotTV")

    /// What a console's picture looks like when the manifest doesn't say.
    static func picture(for system: GameSystem) -> (width: Int, height: Int, aspect: Double, colorLevels: Int, sizeMB: Double) {
        switch system {
        case .nes: (256, 240, 4.0 / 3, 6, 0.4)
        case .snes: (256, 224, 4.0 / 3, 32, 3)
        case .genesis: (320, 224, 4.0 / 3, 8, 2)
        case .gb, .gbc: (160, 144, 10.0 / 9, 32, 1)
        case .gba: (240, 160, 3.0 / 2, 32, 16)
        case .n64: (320, 240, 4.0 / 3, 0, 32)
        case .ps1: (320, 240, 4.0 / 3, 0, 610)
        case .ps2: (640, 448, 4.0 / 3, 0, 3400)
        case .dreamcast, .gamecube: (640, 480, 4.0 / 3, 0, 1360)
        case .wii: (854, 480, 16.0 / 9, 0, 4100)
        case .nds: (256, 384, 2.0 / 3, 0, 128)
        case .n3ds: (400, 480, 5.0 / 6, 0, 900)
        case .psp: (480, 272, 480.0 / 272, 0, 890)
        case .vita: (960, 544, 960.0 / 544, 0, 2100)
        case .wiiu, .nintendoSwitch: (1280, 720, 16.0 / 9, 0, 6800)
        }
    }

    /// Rebuilds the screenshot library from the manifest. Runs at every launch in screenshot mode, so editing the
    /// folder and relaunching is enough. Game ids come from the title, so skins, layouts and saves chosen for a
    /// game stay with it between launches.
    static func seed(_ library: LibraryStore) {
        let fm = FileManager.default
        guard library.gamesDirectory.path.hasPrefix(documents.path) else { return }
        let manifestURL = artFolder.appendingPathComponent("screenshots.json")
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        } catch {
            NSLog("texel-screenshots no usable manifest at %@: %@", manifestURL.path, "\(error)")
            return
        }
        library.games.forEach(library.delete)
        var games: [Game] = []
        var art: [(Game.ID, ArtKind, Data)] = []
        for entry in manifest.games {
            guard let system = GameSystem(rawValue: entry.system) else {
                NSLog("texel-screenshots unknown system %@ for %@", entry.system, entry.title)
                continue
            }
            let defaults = picture(for: system)
            let id = stableID(entry.title + "|" + system.rawValue)
            let folder = "shot-" + id.uuidString
            let directory = library.gamesDirectory.appendingPathComponent(folder, isDirectory: true)
            try? fm.removeItem(at: directory)
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let frames = entry.frames ?? []
            for name in frames {
                try? fm.copyItem(at: artFolder.appendingPathComponent(name), to: directory.appendingPathComponent(name))
            }
            let reel = StillCore.Reel(
                title: entry.title, frames: frames,
                width: entry.width ?? defaults.width, height: entry.height ?? defaults.height,
                aspect: entry.aspect ?? defaults.aspect, colorLevels: entry.colorLevels ?? defaults.colorLevels,
                hold: entry.hold ?? 0)
            let fileName = "game." + StillCore.fileExtension
            try? JSONEncoder().encode(reel).write(to: directory.appendingPathComponent(fileName))

            var game = Game(title: entry.title, system: system, folder: folder, fileName: fileName,
                            sizeBytes: Int64((entry.sizeMB ?? defaults.sizeMB) * 1_000_000))
            game.id = id
            game.isFavorite = entry.favorite ?? false
            if let days = entry.playedDaysAgo {
                // A few hours back as well, so today's game reads "3 hours ago" instead of "seconds ago".
                game.lastPlayedAt = Date().addingTimeInterval(-Double(days) * 86_400 - 3 * 3_600)
            }
            games.append(game)
            if entry.translate != nil || entry.topScreenOnTV != nil {
                var preferences = GamePreferences.read(id)
                preferences.translateText = entry.translate
                preferences.dsTopScreenOnTV = entry.topScreenOnTV
                preferences.save(id)
            }
            // `xcrun simctl openurl <device> texel://game/<id>` opens this game's page for a scripted capture.
            NSLog("texel-screenshots %@ texel://game/%@", entry.title, id.uuidString)

            if let cover = entry.cover, let data = jpeg(artFolder.appendingPathComponent(cover)) {
                art.append((id, .box, data))
                art.append((id, .portrait, data))
            }
            if let wide = entry.wide ?? frames.first, let data = jpeg(artFolder.appendingPathComponent(wide)) {
                art.append((id, .wide, data))
                art.append((id, .hero, data))
            }
        }
        library.add(games)
        for (id, kind, data) in art { library.setArt(data, kind: kind, for: id) }
        NSLog("texel-screenshots library ready: %d games from %@", games.count, artFolder.path)
    }

    private static func jpeg(_ url: URL) -> Data? {
        UIImage(contentsOfFile: url.path)?.jpegData(compressionQuality: 0.92)
    }

    private static func stableID(_ text: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

/// The "core" behind a screenshot-mode game: it plays a short reel of still pictures through the same libretro
/// callbacks a real core uses, at the console's own resolution. `LibretroCore.init(stillPictureAs:)` wraps it.
enum StillCore {
    static let fileExtension = "texelreel"

    struct Reel: Codable {
        var title: String
        var frames: [String]
        var width: Int
        var height: Int
        var aspect: Double
        var colorLevels: Int
        var hold: Double
    }

    private static var reel: Reel?
    private static var pictures: [[UInt32]] = []
    private static var tick: UInt64 = 0
    private static var environment: RetroEnvironment?
    private static var video: RetroVideoRefresh?
    /// `-stillFrame <n>` keeps one frame of the reel on screen (0 is the first).
    private static let pinnedFrame: Int? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "-stillFrame"), at + 1 < arguments.count else { return nil }
        return Int(arguments[at + 1])
    }()

    static let setEnvironment: @convention(c) (RetroEnvironment) -> Void = { StillCore.environment = $0 }
    static let setVideoRefresh: @convention(c) (RetroVideoRefresh) -> Void = { StillCore.video = $0 }
    static let setAudioSample: @convention(c) (RetroAudioSample) -> Void = { _ in }
    static let setAudioSampleBatch: @convention(c) (RetroAudioSampleBatch) -> Void = { _ in }
    static let setInputPoll: @convention(c) (RetroInputPoll) -> Void = { _ in }
    static let setInputState: @convention(c) (RetroInputState) -> Void = { _ in }
    static let nothing: @convention(c) () -> Void = {}

    static let loadGame: @convention(c) (UnsafeRawPointer?) -> Bool = { info in
        guard let path = info?.load(as: RetroGameInfo.self).path else { return false }
        return StillCore.open(URL(fileURLWithPath: String(cString: path)))
    }

    static let unloadGame: @convention(c) () -> Void = {
        StillCore.pictures = []
        StillCore.reel = nil
    }

    static let run: @convention(c) () -> Void = {
        guard let reel = StillCore.reel, !StillCore.pictures.isEmpty else { return }
        StillCore.tick &+= 1
        let count = StillCore.pictures.count
        var index = 0
        if let pinned = StillCore.pinnedFrame {
            index = min(max(pinned, 0), count - 1)
        } else if reel.hold > 0 {
            index = Int(StillCore.tick / UInt64(max(1, reel.hold * 60))) % count
        }
        StillCore.pictures[index].withUnsafeBytes {
            StillCore.video?($0.baseAddress, UInt32(reel.width), UInt32(reel.height), reel.width * 4)
        }
    }

    static let reset: @convention(c) () -> Void = { StillCore.tick = 0 }

    static let getSystemAVInfo: @convention(c) (UnsafeMutableRawPointer?) -> Void = { info in
        guard let reel = StillCore.reel else { return }
        let width = UInt32(reel.width), height = UInt32(reel.height)
        info?.storeBytes(of: RetroSystemAVInfo(baseWidth: width, baseHeight: height, maxWidth: width, maxHeight: height,
                                               aspectRatio: Float(reel.aspect), fps: 60, sampleRate: 48_000),
                         as: RetroSystemAVInfo.self)
    }

    // The whole state is the position in the reel, so saves, rewind and the timeline bring back the right picture.
    static let serializeSize: @convention(c) () -> Int = { MemoryLayout<UInt64>.size }
    static let serialize: @convention(c) (UnsafeMutableRawPointer?, Int) -> Bool = { buffer, size in
        guard let buffer, size >= MemoryLayout<UInt64>.size else { return false }
        buffer.storeBytes(of: StillCore.tick, as: UInt64.self)
        return true
    }
    static let unserialize: @convention(c) (UnsafeRawPointer?, Int) -> Bool = { buffer, size in
        guard let buffer, size >= MemoryLayout<UInt64>.size else { return false }
        StillCore.tick = buffer.loadUnaligned(as: UInt64.self)
        return true
    }

    static let cheatSet: @convention(c) (UInt32, Bool, UnsafePointer<CChar>) -> Void = { _, _, _ in }
    static let getMemoryData: @convention(c) (UInt32) -> UnsafeMutableRawPointer? = { _ in nil }
    static let getMemorySize: @convention(c) (UInt32) -> Int = { _ in 0 }

    private static func open(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url), let reel = try? JSONDecoder().decode(Reel.self, from: data),
              reel.width > 0, reel.height > 0 else { return false }
        let folder = url.deletingLastPathComponent()
        var pictures: [[UInt32]] = []
        for name in reel.frames {
            let image = UIImage(contentsOfFile: folder.appendingPathComponent(name).path) ?? placeholder(reel, note: name + " not added yet")
            if let pixels = render(image, reel: reel) { pictures.append(pixels) }
        }
        if pictures.isEmpty, let pixels = render(placeholder(reel, note: "no frames listed"), reel: reel) { pictures = [pixels] }
        guard !pictures.isEmpty else { return false }
        self.reel = reel
        self.pictures = pictures
        tick = 0
        var format = RetroPixelFormat.xrgb8888.rawValue
        _ = environment?(RetroEnv.setPixelFormat, &format)
        return true
    }

    /// Crops the picture to the console's screen shape, scales it to the console's resolution and, for the older
    /// consoles, bands its colours. That is what gives generated art the texture of a real emulated frame.
    private static func render(_ image: UIImage, reel: Reel) -> [UInt32]? {
        guard var source = image.cgImage else { return nil }
        let sourceWidth = Double(source.width), sourceHeight = Double(source.height)
        if sourceWidth / sourceHeight > reel.aspect {
            let width = (sourceHeight * reel.aspect).rounded()
            source = source.cropping(to: CGRect(x: ((sourceWidth - width) / 2).rounded(), y: 0, width: width, height: sourceHeight)) ?? source
        } else {
            let height = (sourceWidth / reel.aspect).rounded()
            source = source.cropping(to: CGRect(x: 0, y: ((sourceHeight - height) / 2).rounded(), width: sourceWidth, height: height)) ?? source
        }
        var pixels = [UInt32](repeating: 0xFF00_0000, count: reel.width * reel.height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: reel.width, height: reel.height, bitsPerComponent: 8,
                bytesPerRow: reel.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: reel.width, height: reel.height))
            return true
        }
        guard drawn else { return nil }
        if reel.colorLevels > 1 {
            let steps = Double(reel.colorLevels - 1)
            let table = (0..<256).map { UInt32((Double($0) / 255 * steps).rounded() / steps * 255) }
            for index in pixels.indices {
                let pixel = pixels[index]
                pixels[index] = 0xFF00_0000 | table[Int(pixel >> 16 & 0xFF)] << 16 | table[Int(pixel >> 8 & 0xFF)] << 8 | table[Int(pixel & 0xFF)]
            }
        }
        return pixels
    }

    /// Stands in for a picture that hasn't been made yet, so layouts can be checked before the art arrives.
    private static func placeholder(_ reel: Reel, note: String) -> UIImage {
        let size = CGSize(width: 1200, height: (1200 / reel.aspect).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            let seed = reel.title.unicodeScalars.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1.value)) &* 1099511628211 }
            let hue = CGFloat(seed % 360) / 360
            let colors = [UIColor(hue: hue, saturation: 0.75, brightness: 0.55, alpha: 1).cgColor,
                          UIColor(hue: (hue + 0.18).truncatingRemainder(dividingBy: 1), saturation: 0.8, brightness: 0.22, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil) {
                context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            // A ground line and a few blocks, so glow, scaling and filters have edges to show.
            UIColor.black.withAlphaComponent(0.35).setFill()
            context.fill(CGRect(x: 0, y: size.height * 0.78, width: size.width, height: size.height * 0.22))
            UIColor.white.withAlphaComponent(0.85).setFill()
            for block in 0..<5 {
                let x = size.width * (0.12 + 0.17 * CGFloat(block))
                let lift = CGFloat((seed >> UInt64(block * 5)) % 5) * size.height * 0.07
                context.fill(CGRect(x: x, y: size.height * 0.66 - lift, width: size.width * 0.08, height: size.width * 0.08))
            }
            let title = NSAttributedString(string: reel.title, attributes: [
                .font: UIFont.systemFont(ofSize: size.height * 0.11, weight: .heavy), .foregroundColor: UIColor.white])
            title.draw(at: CGPoint(x: size.width * 0.06, y: size.height * 0.08))
            let caption = NSAttributedString(string: "Placeholder · " + note, attributes: [
                .font: UIFont.systemFont(ofSize: size.height * 0.05, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.8)])
            caption.draw(at: CGPoint(x: size.width * 0.06, y: size.height * 0.23))
        }
    }
}
#endif
