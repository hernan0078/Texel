import Foundation

enum GameMemoryCards {
    static func ps2Root(for game: UUID, support: URL) -> URL {
        support.appendingPathComponent("GameSystems/" + game.uuidString)
    }

    static func ps2Directory(for game: UUID, support: URL) -> URL {
        ps2Root(for: game, support: support).appendingPathComponent("pcsx2/memcards")
    }

    /// ARMSX2 locates cards below the system directory supplied by its frontend.
    /// Give each game a local configuration and retain the existing BIOS and resource locations.
    static func preparePS2(for game: UUID, support: URL) throws -> URL {
        let fm = FileManager.default
        let legacy = support.appendingPathComponent("System/pcsx2")
        let root = ps2Root(for: game, support: support)
        let directory = root.appendingPathComponent("pcsx2")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["bios", "resources", "textures", "gamesettings", "patches", "cheats", "cache"] {
            let link = directory.appendingPathComponent(name)
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil || fm.fileExists(atPath: link.path) { continue }
            try fm.createDirectory(at: legacy.appendingPathComponent(name), withIntermediateDirectories: true)
            // Relative links survive an iOS container move during an app upgrade.
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../../System/pcsx2/" + name)
        }
        installPatches(in: legacy.appendingPathComponent("resources"))
        let cards = ps2Directory(for: game, support: support)
        if !fm.fileExists(atPath: cards.path) {
            let old = legacy.appendingPathComponent("memcards")
            let stage = directory.appendingPathComponent(".cards-" + UUID().uuidString)
            defer { try? fm.removeItem(at: stage) }
            if fm.fileExists(atPath: old.path) { try fm.copyItem(at: old, to: stage) }
            else { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
            try fm.moveItem(at: stage, to: cards)
        }
        let config = directory.appendingPathComponent("inis/armsx2-libretro.ini")
        let oldConfig = legacy.appendingPathComponent("inis/armsx2-libretro.ini")
        if !fm.fileExists(atPath: config.path), fm.fileExists(atPath: oldConfig.path) {
            let settings = try String(contentsOf: oldConfig, encoding: .utf8)
            var inFolders = false
            let local = settings.components(separatedBy: "\n").map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("[") { inFolders = trimmed.caseInsensitiveCompare("[Folders]") == .orderedSame }
                if inFolders, let equal = trimmed.firstIndex(of: "="),
                   trimmed[..<equal].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("MemoryCards") == .orderedSame {
                    return "MemoryCards = memcards"
                }
                return line
            }
            try fm.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try local.joined(separator: "\n").write(to: config, atomically: true, encoding: .utf8)
        }
        return root
    }

    /// PCSX2 reads widescreen and no-interlacing patches from resources/patches.zip. The app ships the archive; copy it
    /// in when it's missing or the app carries a different one.
    private static func installPatches(in resources: URL) {
        let fm = FileManager.default
        guard let bundled = Bundle.main.url(forResource: "armsx2_patches", withExtension: "zip") else { return }
        let target = resources.appendingPathComponent("patches.zip")
        let size = { (url: URL) in (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? -1 }
        guard size(target) != size(bundled) else { return }
        try? fm.createDirectory(at: resources, withIntermediateDirectories: true)
        try? fm.removeItem(at: target)
        try? fm.copyItem(at: bundled, to: target)
    }
}
