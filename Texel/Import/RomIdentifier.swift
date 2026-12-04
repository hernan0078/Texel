import Foundation

/// Decides which system a file belongs to, by extension first and by disc header when the extension is shared.
enum RomIdentifier {
    /// Extensions that can be the main file of a game.
    static let romExtensions: Set<String> = [
        "nes", "fds", "unf", "sfc", "smc", "n64", "z64", "v64", "gb", "gbc", "gba", "nds", "dsi",
        "md", "gen", "smd", "cue", "pbp", "chd", "m3u", "cso", "cdi", "gdi", "gcm", "gcz", "wbfs", "wad",
        "rvz", "wia", "wud", "wux", "wua", "rpx", "iso", "ciso", "bin", "3ds", "cci", "cia", "cxi", "3dsx", "elf", "pkg", "nsp", "nro", "xci",
    ]

    static func isRom(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "md" ? isMegaDriveImage(url) : romExtensions.contains(ext)
    }

    static func system(for url: URL) -> GameSystem? {
        switch url.pathExtension.lowercased() {
        case "nes", "fds", "unf": return .nes
        case "sfc", "smc": return .snes
        case "n64", "z64", "v64": return .n64
        case "gb": return .gb
        case "gbc": return .gbc
        case "gba": return .gba
        case "nds", "dsi": return .nds
        case "md": return isMegaDriveImage(url) ? .genesis : nil
        case "gen", "smd": return .genesis
        case "m3u":
            guard let discs = try? DiscFiles.companions(of: url), let first = discs.first else { return nil }
            // Only follow disc images here. A playlist can name itself or another playlist.
            if ["gcm", "gcz", "rvz", "wia", "iso", "ciso", "gdi", "cdi", "chd", "cue"].contains(first.pathExtension.lowercased()),
               let console = system(for: first), [.gamecube, .dreamcast].contains(console) { return console }
            return .ps1
        case "chd": return isGDROM(url) ? .dreamcast : .ps1
        case "cue":
            if let tracks = try? DiscFiles.companions(of: url),
               tracks.contains(where: { track in
                   guard let header = read(track, at: 0, count: 48) else { return false }
                   let magic = "SEGA SEGAKATANA".utf8
                   return header.starts(with: magic) || header.dropFirst(16).starts(with: magic)
               }) { return .dreamcast }
            return .ps1
        case "pbp": return .ps1
        case "cso": return sniffDisc(url) ?? GameIdentifier.playStationSystem(in: url) ?? .psp
        case "gcm", "gcz": return .gamecube
        case "wbfs", "wad": return .wii
        case "rvz", "wia": return sniffWIA(url) ?? .wii
        case "nsp", "nro", "xci": return .nintendoSwitch
        case "wud", "wux", "wua", "rpx", "tmd": return .wiiu
        case "3ds", "cci", "cia", "cxi", "3dsx": return .n3ds
        case "iso", "ciso": return sniffDisc(url) ?? .ps2
        case "cdi", "gdi": return .dreamcast
        case "elf":
            // ELF32, little endian, EM_SH (42). PS2 executables have EM_MIPS.
            if let header = read(url, at: 0, count: 20), header.count == 20,
               header.starts(with: [127, 69, 76, 70, 1, 1]), header[18] == 42, header[19] == 0 { return .dreamcast }
            return .ps2
        case "pkg": return VitaContent.inPackage(url) == nil ? nil : .vita
        case "bin":
            if url.lastPathComponent.lowercased() == "eboot.bin" {
                return VitaContent.inFolder(url.deletingLastPathComponent()) == nil ? nil : .vita
            }
            // A lone .bin is a cartridge dump when small and a disc track when large.
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size <= 8 * 1024 * 1024 ? .genesis : .ps1
        default: return nil
        }
    }

    /// Recognizes installed Vita titles and both Wii U directory layouts before collecting individual files.
    static func launchFile(inGameFolder folder: URL) -> URL? {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        if items.contains(where: { $0.lastPathComponent == "eboot.bin" }), VitaContent.inFolder(folder) != nil {
            return folder.appendingPathComponent("eboot.bin")
        }
        if let tmd = items.first(where: { $0.lastPathComponent.lowercased() == "title.tmd" }) { return tmd }
        guard let code = items.first(where: { $0.lastPathComponent.lowercased() == "code" }),
              items.contains(where: { ["content", "meta"].contains($0.lastPathComponent.lowercased()) }) else { return nil }
        let programs = (try? fm.contentsOfDirectory(at: code, includingPropertiesForKeys: nil)) ?? []
        return programs.first { $0.pathExtension.lowercased() == "rpx" }
    }

    /// A game folder's name as a title. Names in capitals ("SOME GAME 3D") become "Some Game 3D".
    static func cleanTitle(fromFolder folder: URL) -> String {
        let name = cleanTitle(from: folder.appendingPathExtension("x"))
        guard name == name.uppercased() else { return name }
        return name.split(separator: " ").map { word -> String in
            guard let first = word.first, first.isLetter, word.count > 3 || word.allSatisfy(\.isLetter) else { return String(word) }
            return first.uppercased() + word.dropFirst().lowercased()
        }.joined(separator: " ")
    }

    /// Turns "Some_Game (USA) [!].iso" into "Some Game".
    static func cleanTitle(from url: URL) -> String {
        var name = url.deletingPathExtension().lastPathComponent
        // NKit images keep their format in a second extension ("Mario Kart Wii.nkit.iso").
        if name.lowercased().hasSuffix(".nkit") { name = String(name.dropLast(5)) }
        name = name.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: "_", with: " ")
        name = name.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? url.deletingPathExtension().lastPathComponent : name
    }

    // MARK: Header sniffing

    /// Markdown documents commonly accompany games in archives. A binary reset vector also
    /// identifies headerless Mega Drive homebrew, so the SEGA header need not be present.
    private static func isMegaDriveImage(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return true }
        defer { try? file.close() }
        guard let prefix = try? file.read(upToCount: 512), !prefix.isEmpty else { return false }
        if prefix.dropFirst(0x100).starts(with: "SEGA".utf8) { return true }
        if prefix.starts(with: [0xff, 0xfe]) || prefix.starts(with: [0xfe, 0xff]) { return false }
        return prefix.contains { byte in
            byte == 0x7f || (byte < 0x20 && byte != 0x09 && byte != 0x0a && byte != 0x0d)
        }
    }

    private static func read(_ url: URL, at offset: UInt64, count: Int) -> [UInt8]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: count), data.count == count else { return nil }
        return [UInt8](data)
    }

    /// libchdr identifies Dreamcast discs by a GD-ROM track record in the metadata chain.
    private static func isGDROM(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 56), header.count == 56,
              header.starts(with: "MComprHD".utf8) else { return false }
        let version = header[12..<16].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard (3...5).contains(version) else { return false }
        let field = version == 5 ? 48 : 36
        var offset = header[field..<(field + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        var visited = Set<UInt64>()
        while offset != 0, visited.count < 128, visited.insert(offset).inserted {
            guard (try? file.seek(toOffset: offset)) != nil,
                  let record = try? file.read(upToCount: 16), record.count == 16 else { break }
            if record.starts(with: "CHGD".utf8) || record.starts(with: "CHGT".utf8) { return true }
            offset = record[8..<16].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        return false
    }

    /// .iso is shared by four systems. GameCube and Wii discs carry magic words; PSP and PS2 name themselves in the ISO 9660 volume descriptor.
    private static func sniffDisc(_ url: URL) -> GameSystem? {
        guard let image = DiscImageReader(url: url) else { return nil }
        if let head = image.read(at: 0, count: 0x20) {
            if Array(head[0x1C..<0x20]) == [0xC2, 0x33, 0x9F, 0x3D] { return .gamecube }
            if Array(head[0x18..<0x1C]) == [0x5D, 0x1C, 0x9E, 0xA3] { return .wii }
        }
        if let descriptor = image.read(at: 0x8008, count: 32) {
            let systemID = String(decoding: descriptor, as: UTF8.self)
            if systemID.contains("PSP GAME") { return .psp }
            if systemID.contains("PLAYSTATION") { return .ps2 }
        }
        return nil
    }

    /// RVZ and WIA store the disc type as a big-endian word at 0x48: 1 is GameCube, 2 is Wii.
    private static func sniffWIA(_ url: URL) -> GameSystem? {
        guard let word = read(url, at: 0x48, count: 4) else { return nil }
        switch word {
        case [0, 0, 0, 1]: return .gamecube
        case [0, 0, 0, 2]: return .wii
        default: return nil
        }
    }
}
