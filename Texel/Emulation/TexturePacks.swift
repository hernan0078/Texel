import Foundation

/// HD texture packs the player adds from the Files app. Each core loads replacements from its own folder, named by the
/// game's ID; Texel copies a pack there and turns on the core's texture loading for that game.
///
/// | Console | Folder (under Application Support/System) | Pack named by |
/// |---|---|---|
/// | GameCube, Wii | `User/Load/Textures/<ID>` (Dolphin) | disc ID, `GALE01` (or its first three characters) |
/// | PlayStation 2 | `pcsx2/textures/<serial>/replacements` (ARMSX2) | `SLUS-20946` |
/// | PSP | `PPSSPP/PSP/TEXTURES/<ID>` | `ULUS10041` |
/// | 3DS | `Azahar/load/textures/<title ID>` | `0004000000030800` |
enum TexturePacks {
    static func supports(_ system: GameSystem) -> Bool {
        [.gamecube, .wii, .ps2, .psp, .n3ds].contains(system)
    }

    private static var system: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "System", directoryHint: .isDirectory)
    }

    /// The folder that holds every pack for this console.
    static func root(for console: GameSystem) -> URL? {
        switch console {
        case .gamecube, .wii: system.appending(path: "User/Load/Textures", directoryHint: .isDirectory)
        case .ps2: system.appending(path: "pcsx2/textures", directoryHint: .isDirectory)
        case .psp: system.appending(path: "PPSSPP/PSP/TEXTURES", directoryHint: .isDirectory)
        case .n3ds: system.appending(path: "Azahar/load/textures", directoryHint: .isDirectory)
        default: nil
        }
    }

    /// Whether a folder name is a game ID the console's packs use.
    static func isGameID(_ name: String, for console: GameSystem) -> Bool {
        let pattern: String
        switch console {
        case .gamecube, .wii: pattern = #"^[A-Z0-9]{6}$|^[A-Z0-9]{3}$"#
        case .ps2: pattern = #"^[A-Z]{4}-\d{5}$"#
        case .psp: pattern = #"^[A-Z]{4}\d{5}$"#
        case .n3ds: pattern = #"^[0-9A-Fa-f]{16}$"#
        default: return false
        }
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    /// The game's ID as its console's packs name it, read from the game file. Nil when the file doesn't say (a 3DS
    /// .cia, a disc in an unknown container); the pack's own folder name is used then.
    static func gameID(for game: Game, file: URL) -> String? {
        switch game.system {
        case .gamecube, .wii:
            return GameIdentifier.serial(primary: file, extras: (try? DiscFiles.companions(of: file)) ?? [], system: game.system)
        case .psp:
            return GameIdentifier.serial(primary: file, extras: [], system: .psp)
        case .ps2:
            // "SLUS20946" → "SLUS-20946", as PCSX2 names texture folders.
            guard let serial = GameIdentifier.serial(primary: file, extras: (try? DiscFiles.companions(of: file)) ?? [], system: .ps2),
                  serial.count == 9 else { return nil }
            return serial.prefix(4) + "-" + serial.dropFirst(4)
        case .n3ds:
            return threeDSTitleID(file).map { String(format: "%016llX", $0) }
        default:
            return nil
        }
    }

    /// A .3ds/.cci image's media ID or a .cxi's program ID: the title ID Azahar names texture folders by.
    private static func threeDSTitleID(_ url: URL) -> UInt64? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 0x200), header.count == 0x200 else { return nil }
        let magic = String(decoding: header[0x100..<0x104], as: UTF8.self)
        let offset: Int
        switch magic {
        case "NCSD": offset = 0x108
        case "NCCH": offset = 0x118
        default: return nil
        }
        return header[offset..<offset + 8].enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << (8 * UInt64($1.offset))) }
    }

    /// Packs already installed for the game: its own ID's folder, plus a three-character GameCube/Wii folder.
    static func installed(for game: Game, file: URL) -> [String] {
        guard let root = root(for: game.system), let id = gameID(for: game, file: file) else { return [] }
        var names = [id]
        if [.gamecube, .wii].contains(game.system) { names.append(String(id.prefix(3))) }
        return names.filter { name in
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains { !$0.hasPrefix(".") }
        }
    }

    enum InstallError: LocalizedError {
        case unknownGame, empty

        var errorDescription: String? {
            switch self {
            case .unknownGame:
                "Texel couldn't tell which game this pack is for. Name its folder with the game's ID (for example GALE01, SLUS-20946, ULUS10041 or a 3DS title ID) and add it again."
            case .empty: "There are no textures in it."
            }
        }
    }

    /// Copies a pack (a folder or an archive) into the console's texture folder and returns the ID it went under.
    static func install(_ source: URL, for game: Game, file: URL) throws -> String {
        let fm = FileManager.default
        guard let root = root(for: game.system) else { throw InstallError.unknownGame }
        let staging = fm.temporaryDirectory.appending(path: "TexturePack-" + UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: staging) }

        var folder = source
        if let kind = ArchiveKind.detect(source), !source.hasDirectoryPath {
            try ArchiveExtractor.extract(source, kind: kind, to: staging)
            folder = staging
        }

        // A folder named by the game's ID, at most two levels down, is the pack itself; otherwise its contents go
        // under the ID read from the game file.
        let id: String
        let content: URL
        if let named = idFolder(in: folder, console: game.system, depth: 2) {
            id = named.lastPathComponent
            content = named
        } else if let own = gameID(for: game, file: file) {
            id = own
            content = singleWrapper(folder) ?? folder
        } else {
            throw InstallError.unknownGame
        }
        guard hasFiles(content) else { throw InstallError.empty }

        // PCSX2 reads a game's replacements from a "replacements" folder inside the serial's.
        var destination = root.appending(path: id, directoryHint: .isDirectory)
        if game.system == .ps2, !fm.fileExists(atPath: content.appending(path: "replacements").path) {
            destination = destination.appending(path: "replacements", directoryHint: .isDirectory)
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try merge(content, into: destination)
        return id
    }

    /// Removes the game's packs.
    static func remove(for game: Game, file: URL) {
        guard let root = root(for: game.system) else { return }
        for name in installed(for: game, file: file) {
            try? FileManager.default.removeItem(at: root.appending(path: name, directoryHint: .isDirectory))
        }
    }

    private static func idFolder(in folder: URL, console: GameSystem, depth: Int) -> URL? {
        if isGameID(folder.lastPathComponent, for: console) { return folder }
        guard depth > 0 else { return nil }
        for child in subfolders(folder) {
            if let found = idFolder(in: child, console: console, depth: depth - 1) { return found }
        }
        return nil
    }

    /// An archive's one top-level folder, which packs often wrap everything in.
    private static func singleWrapper(_ folder: URL) -> URL? {
        let items = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "__MACOSX" }
        guard items.count == 1, items[0].hasDirectoryPath else { return nil }
        return items[0]
    }

    private static func subfolders(_ folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && !$0.lastPathComponent.hasPrefix(".") }
    }

    private static func hasFiles(_ folder: URL) -> Bool {
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        while let item = walker?.nextObject() as? URL {
            if (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { return true }
        }
        return false
    }

    /// Copies every file into the destination, replacing files of the same name, so a pack can be updated in place.
    private static func merge(_ source: URL, into destination: URL) throws {
        let fm = FileManager.default
        for item in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey]) {
            let name = item.lastPathComponent
            guard !name.hasPrefix("."), name != "__MACOSX" else { continue }
            let target = destination.appending(path: name)
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                try merge(item, into: target)
            } else {
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.copyItem(at: item, to: target)
            }
        }
    }

    /// ARMSX2 has no core option for texture replacement; its settings file has one. Set it for this game.
    static func setPS2Replacements(_ enabled: Bool, settings root: URL) {
        let file = root.appending(path: "pcsx2/inis/armsx2-libretro.ini")
        var lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        let section = "[EmuCore/GS]", key = "LoadTextureReplacements"
        let value = "\(key) = \(enabled ? "true" : "false")"
        if let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == section }) {
            var index = start + 1
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("[") {
                if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(key + " ") || lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(key + "=") {
                    lines[index] = value
                    try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
                    return
                }
                index += 1
            }
            lines.insert(value, at: start + 1)
        } else {
            if lines.last?.isEmpty == false { lines.append("") }
            lines += [section, value]
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}
