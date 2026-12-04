import Foundation
import UIKit

/// The shapes of artwork Texel keeps for a game. Which one is shown depends on where it appears.
enum ArtKind: String, CaseIterable, Identifiable {
    /// Landscape art for wide library tiles and the featured quick-play game.
    case wide
    /// Tall art for the quick-play shelf and portrait library tiles.
    case portrait
    /// The console's own box scan, for when one system is selected.
    case box
    /// Panoramic art, also available as a fallback for a missing wide cover.
    case hero

    var id: String { rawValue }

    func aspectRatio(for system: GameSystem? = nil) -> CGFloat {
        switch self {
        case .wide: 920.0 / 430.0
        case .portrait: 600.0 / 900.0
        case .hero: 1920.0 / 620.0
        case .box: system?.boxAspect ?? 1
        }
    }

    var label: String {
        switch self {
        case .wide: "Wide"
        case .portrait: "Portrait"
        case .box: "Box"
        case .hero: "Banner"
        }
    }

    /// What to show when this kind is missing, best substitute first.
    var fallbacks: [ArtKind] {
        switch self {
        case .wide: [.box, .portrait, .hero]
        case .portrait: [.box, .wide, .hero]
        case .box: [.portrait, .wide, .hero]
        case .hero: [.wide, .box, .portrait]
        }
    }
}

/// Where artwork lives on disk: one JPEG per game and kind in Application Support/Covers.
enum CoverFiles {
    static var directory: URL {
        let fm = FileManager.default
        let url = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Covers", isDirectory: true)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func url(for id: UUID, kind: ArtKind) -> URL {
        directory.appendingPathComponent("\(id.uuidString)-\(kind.rawValue).jpg")
    }

    /// Covers saved before there were several kinds were all box scans.
    private static func legacyURL(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".jpg")
    }

    static func removeAll(for id: UUID) {
        let fm = FileManager.default
        ArtKind.allCases.forEach { try? fm.removeItem(at: url(for: id, kind: $0)) }
        try? fm.removeItem(at: legacyURL(for: id))
    }

    static func has(_ kind: ArtKind, for id: UUID) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: url(for: id, kind: kind).path)
            || (kind == .box && fm.fileExists(atPath: legacyURL(for: id).path))
    }

    private static let cache = NSCache<NSString, UIImage>()

    /// The image of exactly this kind, if the game has one.
    static func image(for game: Game, exactly kind: ArtKind) -> UIImage? {
        guard let stamp = game.coverUpdatedAt else { return nil }
        let key = "\(game.id.uuidString)-\(kind.rawValue)-\(stamp.timeIntervalSince1970)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        var image = UIImage(contentsOfFile: url(for: game.id, kind: kind).path)
        if image == nil, kind == .box { image = UIImage(contentsOfFile: legacyURL(for: game.id).path) }
        guard let image else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    /// Honor the chosen slot, then compare the proportions of actual covers.
    /// SteamGridDB heroes are backgrounds and can contain scenery alone.
    static func image(for game: Game, preferring kind: ArtKind, fitting aspect: CGFloat? = nil) -> UIImage? {
        if let chosen = image(for: game, exactly: kind) { return chosen }
        var best: UIImage?
        var bestCoverage: CGFloat = 0
        for candidate in kind.fallbacks {
            if candidate == .hero, let best { return best }
            guard let image = image(for: game, exactly: candidate) else { continue }
            guard let aspect else { return image }
            let occupied = coverage(of: image, in: aspect)
            if occupied > bestCoverage {
                best = image
                bestCoverage = occupied
            }
        }
        return best
    }

    /// Fraction of a tile occupied when the whole image is shown at its original proportions.
    static func coverage(of image: UIImage, in aspect: CGFloat) -> CGFloat {
        guard aspect > 0, image.size.width > 0, image.size.height > 0 else { return 0 }
        let ratio = image.size.width / image.size.height
        return min(ratio / aspect, aspect / ratio)
    }

    /// A tiny color sample can fill the margins of a mismatched scan without blurring a second full-size image on scroll.
    static func colorField(for image: UIImage, game: Game, slot: ArtKind) -> UIImage {
        let key = "\(game.id)-\(slot.rawValue)-\(game.coverUpdatedAt?.timeIntervalSince1970 ?? 0)-matte" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let size = CGSize(width: 4, height: 4)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let field = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .high
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        cache.setObject(field, forKey: key)
        return field
    }

    /// Scales a cover down to at most 960 points on its long side and encodes it as JPEG.
    static func normalized(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, 960 / max(longest, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return scaled.jpegData(compressionQuality: 0.86)
    }
}

/// Finds box art by matching a game's name against the libretro-thumbnails database on GitHub.
/// The match is by name: the file's own name is tried first, then the closest title in that system's list.
actor CoverArt {
    static let shared = CoverArt()

    struct Match {
        /// The database's canonical name, for example "Some Game (USA)".
        let name: String
        let data: Data
    }

    private var listings: [GameSystem: [String]] = [:]

    private static func repository(for system: GameSystem) -> String {
        switch system {
        case .nes: "Nintendo_-_Nintendo_Entertainment_System"
        case .snes: "Nintendo_-_Super_Nintendo_Entertainment_System"
        case .genesis: "Sega_-_Mega_Drive_-_Genesis"
        case .dreamcast: "Sega_-_Dreamcast"
        case .gb: "Nintendo_-_Game_Boy"
        case .gbc: "Nintendo_-_Game_Boy_Color"
        case .n64: "Nintendo_-_Nintendo_64"
        case .ps1: "Sony_-_PlayStation"
        case .gba: "Nintendo_-_Game_Boy_Advance"
        case .ps2: "Sony_-_PlayStation_2"
        case .gamecube: "Nintendo_-_GameCube"
        case .nds: "Nintendo_-_Nintendo_DS"
        case .psp: "Sony_-_PlayStation_Portable"
        case .vita: "Sony_-_PlayStation_Vita"
        case .wii: "Nintendo_-_Wii"
        case .n3ds: "Nintendo_-_Nintendo_3DS"
        case .nintendoSwitch: "Nintendo_-_Nintendo_Switch"
        case .wiiu: "Nintendo_-_Wii_U"
        }
    }

    func find(originalName: String, title: String, system: GameSystem) async -> Match? {
        // The libretro database has no Switch collection (404, Nov 2026); its art comes from SteamGridDB only.
        guard system != .nintendoSwitch else { return nil }
        // The database replaces these characters in file names.
        let direct = String(originalName.map { "&*/:`<>?\\|\"".contains($0) ? "_" : $0 })
        if let data = await download(direct, system: system) {
            return Match(name: direct, data: data)
        }
        guard let name = Self.bestMatch(for: title, in: await listing(for: system)),
              let data = await download(name, system: system) else { return nil }
        return Match(name: name, data: data)
    }

    /// One image the user can pick as a cover.
    struct Option: Identifiable, Hashable {
        enum Kind: String, CaseIterable {
            case wide, portrait, square, banner, box = "Named_Boxarts", title = "Named_Titles", gameplay = "Named_Snaps"
            /// The kinds that are folders in the libretro thumbnails database.
            static let scans: [Kind] = [.box, .title, .gameplay]
            var label: String {
                switch self {
                case .wide: "Wide art"
                case .portrait: "Portrait art"
                case .square: "Square art"
                case .banner: "Banner"
                case .box: "Box"
                case .title: "Title screen"
                case .gameplay: "Gameplay"
                }
            }
        }

        let name: String
        let kind: Kind
        let url: URL
        /// A smaller image for lists, when the source offers one.
        var thumb: URL?
        var id: URL { url }

        /// The region tag from the database name, such as "USA".
        var region: String {
            guard let open = name.firstIndex(of: "("), let close = name[open...].firstIndex(of: ")") else { return "" }
            return String(name[name.index(after: open)..<close])
        }
    }

    /// The images a user can choose from for one artwork slot. Box scans, title screens and gameplay shots
    /// come from the libretro database; the other shapes come from SteamGridDB.
    func options(for kind: ArtKind, originalName: String, title: String, system: GameSystem) async -> [Option] {
        if kind != .box {
            guard let game = await SteamGridDB.game(for: title, exactOnly: false) else { return [] }
            return await SteamGridDB.images(kind, for: game, offerOtherShapes: true)
        }
        let wanted = Self.key(title)
        guard wanted.count >= 3 else { return [] }
        let names = await listing(for: system)
        var matches = names.filter { Self.key($0) == wanted }
        if matches.isEmpty, wanted.count >= 6 { matches = names.filter { Self.key($0).hasPrefix(wanted) } }
        if let exact = matches.firstIndex(of: originalName) { matches.swapAt(0, exact) }
        var options: [Option] = []
        for name in matches.prefix(6) {
            for scan in Option.Kind.scans {
                if let url = Self.imageURL(name, kind: scan, system: system) {
                    options.append(Option(name: name, kind: scan, url: url))
                }
            }
        }
        return Option.Kind.scans.flatMap { scan in options.filter { $0.kind == scan } }
    }

    /// Fetches every kind of artwork for a game: the box scan, plus wide, portrait and banner art when the
    /// service knows the game by exactly this name.
    func fetchAll(originalName: String, title: String, system: GameSystem,
                  kinds: Set<ArtKind> = Set(ArtKind.allCases)) async -> [ArtKind: Data] {
        // Screenshot mode supplies its own art; a lookup could put a real game's cover on an invented title.
        if ScreenshotMode.isOn { return [:] }
        var art: [ArtKind: Data] = [:]
        if kinds.contains(.box), let box = await find(originalName: originalName, title: title, system: system) {
            art[.box] = box.data
        }
        let catalogKinds = [ArtKind.wide, .portrait, .hero].filter(kinds.contains)
        guard !catalogKinds.isEmpty, let game = await SteamGridDB.game(for: title, exactOnly: true) else { return art }
        for kind in catalogKinds {
            if let first = await SteamGridDB.images(kind, for: game, limit: 1).first, let data = await download(first) {
                art[kind] = data
            }
        }
        return art
    }

    func download(_ option: Option) async -> Data? {
        await Self.image(at: option.url)
    }

    /// Downloads one image. The libretro database stores some names as symbolic links to another file in the same
    /// folder (about one PSP box in eight); GitHub serves those as the target's name, so that file is fetched instead.
    static func image(at url: URL, followingLinks: Int = 2) async -> Data? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        if let image = CoverFiles.normalized(data) { return image }
        guard followingLinks > 0, data.count < 512, let target = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              target.hasSuffix(".png"), !target.contains("/"),
              let encoded = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let linked = URL(string: encoded, relativeTo: url.deletingLastPathComponent())?.absoluteURL else { return nil }
        return await image(at: linked, followingLinks: followingLinks - 1)
    }

    private static func imageURL(_ name: String, kind: Option.Kind, system: GameSystem) -> URL? {
        guard let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return URL(string: "https://raw.githubusercontent.com/libretro-thumbnails/\(repository(for: system))/master/\(kind.rawValue)/\(encoded).png")
    }

    // MARK: Matching

    /// Reduces a name to comparable words: no region tags, punctuation, articles or case.
    static func key(_ name: String) -> String {
        let untagged = name.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        return untagged.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && $0 != "the" && $0 != "and" }
            .joined()
    }

    static func bestMatch(for title: String, in names: [String]) -> String? {
        let wanted = key(title)
        guard wanted.count >= 3 else { return nil }
        var candidates = names.filter { key($0) == wanted }
        if candidates.isEmpty, wanted.count >= 6 {
            candidates = names.filter { key($0).hasPrefix(wanted) }
        }
        func rank(_ name: String) -> Int {
            if name.contains("(USA") { return 0 }
            if name.contains("(World") { return 1 }
            if name.contains("(Europe") { return 2 }
            return 3
        }
        return candidates.min { (rank($0), $0.count) < (rank($1), $1.count) }
    }

    // MARK: Network

    private func download(_ name: String, system: GameSystem) async -> Data? {
        guard let url = Self.imageURL(name, kind: .box, system: system) else { return nil }
        return await Self.image(at: url)
    }

    /// The list of box art names for one system, cached on disk for two weeks.
    private func listing(for system: GameSystem) async -> [String] {
        if let cached = listings[system] { return cached }
        let fm = FileManager.default
        let folder = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("CoverIndex", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(system.rawValue + ".json")

        if let modified = (try? fm.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < 14 * 86_400,
           let data = try? Data(contentsOf: file), let names = try? JSONDecoder().decode([String].self, from: data) {
            listings[system] = names
            return names
        }

        // Only the box art folder is listed: a recursive listing of the whole repository is too large for GitHub to
        // answer for the biggest consoles (PS2 and Wii failed with HTTP 500, Nov 2026).
        struct Tree: Decodable {
            struct Entry: Decodable { let path: String; let sha: String }
            let tree: [Entry]
        }
        func tree(_ reference: String) async -> Tree? {
            guard let url = URL(string: "https://api.github.com/repos/libretro-thumbnails/\(Self.repository(for: system))/git/trees/\(reference)") else { return nil }
            var request = URLRequest(url: url)
            request.setValue("Texel", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try? JSONDecoder().decode(Tree.self, from: data)
        }
        guard let root = await tree("master"), let folder = root.tree.first(where: { $0.path == "Named_Boxarts" }),
              let boxes = await tree(folder.sha) else { return [] }
        let names = boxes.tree.compactMap { entry -> String? in
            entry.path.hasSuffix(".png") ? String(entry.path.dropLast(4)) : nil
        }
        listings[system] = names
        if let encoded = try? JSONEncoder().encode(names) { try? encoded.write(to: file) }
        return names
    }
}
