import Foundation
import zlib

/// Identifies a game by what is in the file rather than what the file is called:
/// a CRC-32 checksum for cartridge systems and the disc's own serial number for disc systems.
/// Both are looked up in the libretro database, which gives the game's canonical name.
actor GameIdentifier {
    static let shared = GameIdentifier()

    private var indexes: [GameSystem: [String: String]] = [:]

    private enum Method { case checksum, serial }

    private static func source(for system: GameSystem) -> (path: String, method: Method)? {
        switch system {
        case .nes: ("metadat/no-intro/Nintendo - Nintendo Entertainment System.dat", .checksum)
        case .snes: ("metadat/no-intro/Nintendo - Super Nintendo Entertainment System.dat", .checksum)
        case .genesis: ("metadat/no-intro/Sega - Mega Drive - Genesis.dat", .checksum)
        case .gb: ("metadat/no-intro/Nintendo - Game Boy.dat", .checksum)
        case .gbc: ("metadat/no-intro/Nintendo - Game Boy Color.dat", .checksum)
        case .n64: ("metadat/no-intro/Nintendo - Nintendo 64.dat", .checksum)
        case .gba: ("metadat/no-intro/Nintendo - Game Boy Advance.dat", .checksum)
        case .nds: ("metadat/no-intro/Nintendo - Nintendo DS.dat", .checksum)
        case .ps1: ("metadat/redump/Sony - PlayStation.dat", .serial)
        case .ps2: ("metadat/redump/Sony - PlayStation 2.dat", .serial)
        case .psp: ("metadat/redump/Sony - PlayStation Portable.dat", .serial)
        case .gamecube: ("dat/Nintendo - GameCube.dat", .serial)
        case .wii: ("dat/Nintendo - Wii.dat", .serial)
        case .dreamcast: ("metadat/redump/Sega - Dreamcast.dat", .serial)
        case .wiiu, .n3ds, .vita, .nintendoSwitch: nil
        }
    }

    /// The database name for this game, for example "Some Game (USA)", or nil when it isn't recognised.
    func identify(primary: URL, extras: [URL], system: GameSystem) async -> String? {
        guard let source = Self.source(for: system) else { return nil }
        if system == .dreamcast {
            guard let header = Self.dreamcastHeader(primary: primary, extras: extras) else { return nil }
            let names = await index(for: system, path: source.path)
            if let match = names[header.serial] { return match }
            // Some US discs print MK- on the boot header while Redump indexes the numeric retail serial.
            let digits = header.serial.dropFirst(2)
            if header.region == "U", header.serial.hasPrefix("MK"), !digits.isEmpty, digits.allSatisfy(\.isNumber),
               let match = names[String(digits)], match.contains("(USA)") { return match }
            return nil
        }
        let keys: [String]
        switch source.method {
        case .checksum: keys = Self.checksums(of: primary, system: system)
        case .serial: keys = Self.serial(primary: primary, extras: extras, system: system).map { [$0] } ?? []
        }
        guard !keys.isEmpty else { return nil }
        let names = await index(for: system, path: source.path)
        if let exact = names[keys[0]] { return exact }
        let reconstructed = Set(keys.dropFirst().compactMap { names[$0] })
        return reconstructed.count == 1 ? reconstructed.first : nil
    }

    /// Turns a database name into a title: no region tags, and "Legend, The - Sub" becomes "The Legend - Sub".
    static func displayTitle(fromDatabaseName name: String) -> String {
        var title = name.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        title = title.replacingOccurrences(of: #"^(.*?), (The|A|An)(?= - |$)"#, with: "$2 $1", options: .regularExpression)
        return title.trimmingCharacters(in: .whitespaces)
    }

    static func normalizedSerial(_ serial: String) -> String {
        serial.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: Checksums

    static func checksums(of url: URL, system: GameSystem) -> [String] {
        guard var data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else { return [] }
        switch system {
        case .nes where data.starts(with: [0x4E, 0x45, 0x53, 0x1A]):
            // The database hashes the cartridge data without the 16-byte iNES header.
            data = data.dropFirst(16)
        case .snes where data.count % 1024 == 512:
            // Copier header.
            data = data.dropFirst(512)
        case .n64:
            data = bigEndianN64(Data(data))
        default:
            break
        }
        let value = data.withUnsafeBytes { buffer -> UInt in
            var crc = crc32(0, nil, 0)
            var offset = 0
            let bytes = buffer.bindMemory(to: UInt8.self)
            while offset < bytes.count {
                let count = min(1 << 20, bytes.count - offset)
                crc = crc32(crc, bytes.baseAddress! + offset, UInt32(count))
                offset += count
            }
            return crc
        }
        var values = [value]
        // A DS trimmer can remove cartridge filler after the game's used data. Try both
        // common fills against the full-dump database while retaining the unmodified CRC first.
        if system == .nds, data.count >= 0x200, data[0x14] <= 12 {
            let capacity = (128 * 1024) << Int(data[0x14])
            let used = data[0x80..<0x84].reversed().reduce(0) { ($0 << 8) | Int($1) }
            if used >= 0x200, used <= data.count, data.count < capacity {
                for fill: UInt8 in [0xFF, 0x00] {
                    values.append(crc(appending: capacity - data.count, copiesOf: fill, to: value))
                }
            }
        }
        return values.map { String(format: "%08X", $0) }
    }

    /// Combine CRCs for successively doubled filler blocks without allocating or hashing a padded ROM.
    private static func crc(appending count: Int, copiesOf byte: UInt8, to prefix: UInt) -> UInt {
        var byte = byte
        var blockCRC = crc32(0, &byte, 1)
        var blockSize = 1
        var remaining = count
        var crc = prefix
        while remaining > 0 {
            if remaining & 1 != 0 { crc = crc32_combine(crc, blockCRC, blockSize) }
            remaining >>= 1
            if remaining > 0 {
                blockCRC = crc32_combine(blockCRC, blockCRC, blockSize)
                blockSize *= 2
            }
        }
        return crc
    }

    /// N64 dumps come in three byte orders; the database uses big-endian (.z64).
    private static func bigEndianN64(_ data: Data) -> Data {
        guard data.count >= 4 else { return data }
        var bytes = [UInt8](data)
        if bytes[0] == 0x37, bytes[1] == 0x80 {
            for index in stride(from: 0, to: bytes.count - 1, by: 2) { bytes.swapAt(index, index + 1) }
        } else if bytes[0] == 0x40, bytes[1] == 0x12 {
            for index in stride(from: 0, to: bytes.count - 3, by: 4) {
                bytes.swapAt(index, index + 3)
                bytes.swapAt(index + 1, index + 2)
            }
        }
        return Data(bytes)
    }

    // MARK: Disc serials

    static func playStationSystem(in url: URL) -> GameSystem? {
        guard let config = ISO9660(url: url)?.file(named: "SYSTEM.CNF") else { return nil }
        let text = String(decoding: config, as: UTF8.self)
        if text.range(of: #"(?im)^\s*BOOT2\s*="#, options: .regularExpression) != nil { return .ps2 }
        if text.range(of: #"(?im)^\s*BOOT\s*="#, options: .regularExpression) != nil { return .ps1 }
        return nil
    }

    static func serial(primary: URL, extras: [URL], system: GameSystem) -> String? {
        let ext = primary.pathExtension.lowercased()
        switch system {
        case .dreamcast:
            return dreamcastHeader(primary: primary, extras: extras)?.serial

        case .gamecube, .wii:
            // The six-character game ID opens the disc header; container formats keep a copy further in.
            if ext == "m3u", let disc = extras.first(where: { ["iso", "gcm", "rvz", "wia"].contains($0.pathExtension.lowercased()) }) {
                return serial(primary: disc, extras: [], system: system)
            }
            let offset: UInt64
            switch ext {
            case "iso", "gcm": offset = 0
            case "wbfs": offset = 0x200
            case "rvz", "wia": offset = 0x58
            default: return nil
            }
            guard let bytes = read(primary, at: offset, count: 6),
                  bytes.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) }) else { return nil }
            return String(decoding: bytes, as: UTF8.self)

        case .ps1, .ps2:
            // A .cue points at its track files; the first track holds the filesystem.
            let image = ext == "cue" ? (extras.sorted { $0.lastPathComponent < $1.lastPathComponent }.first ?? primary) : primary
            guard let disc = ISO9660(url: image), let config = disc.file(named: "SYSTEM.CNF") else { return nil }
            let text = String(decoding: config, as: UTF8.self)
            guard let match = text.range(of: #"[A-Z]{4}[_-]\d{3}\.\d{2}"#, options: .regularExpression) else { return nil }
            return normalizedSerial(String(text[match]))

        case .psp:
            guard ["iso", "cso", "ciso"].contains(ext), let disc = ISO9660(url: primary), let data = disc.file(named: "UMD_DATA.BIN") else { return nil }
            let text = String(decoding: data.prefix(16), as: UTF8.self)
            return normalizedSerial(String(text.split(separator: "|").first ?? ""))

        default:
            return nil
        }
    }

    private static func dreamcastHeader(primary: URL, extras: [URL]) -> (serial: String, region: String)? {
        let ext = primary.pathExtension.lowercased()
        let tracks = ["cue", "gdi", "m3u"].contains(ext) ? ((try? DiscFiles.companions(of: primary)) ?? []) : [primary]
        for track in tracks + extras {
            guard let header = read(track, at: 0, count: 128) else { continue }
            // IP.BIN begins at sector zero in cooked tracks, or after a raw sector header.
            for start in [0, 16, 24] where header.dropFirst(start).starts(with: "SEGA SEGAKATANA".utf8) {
                let field = header[(start + 64)..<(start + 74)]
                guard field.allSatisfy({ (32...126).contains($0) }) else { continue }
                let serial = normalizedSerial(String(decoding: field, as: UTF8.self))
                if !serial.isEmpty {
                    let region = String(decoding: header[(start + 48)..<(start + 56)], as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces)
                    return (serial, region)
                }
            }
        }
        return nil
    }

    private static func read(_ url: URL, at offset: UInt64, count: Int) -> [UInt8]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: count), data.count == count else { return nil }
        return [UInt8](data)
    }

    /// Just enough of the ISO 9660 filesystem to read one file from a disc's root folder.
    /// Handles plain 2048-byte images and raw 2352-byte CD images.
    private struct ISO9660 {
        let image: DiscImageReader
        let sectorSize: UInt64
        let dataOffset: UInt64
        let rootExtent: UInt32
        let rootLength: UInt32

        init?(url: URL) {
            guard let image = DiscImageReader(url: url) else { return nil }
            self.image = image
            var layout: (UInt64, UInt64)?
            for candidate in [(UInt64(2048), UInt64(0)), (UInt64(2352), UInt64(24)), (UInt64(2352), UInt64(16))] {
                if let magic = image.read(at: 16 * candidate.0 + candidate.1 + 1, count: 5), String(decoding: magic, as: UTF8.self) == "CD001" {
                    layout = candidate
                    break
                }
            }
            guard let layout else { return nil }
            sectorSize = layout.0
            dataOffset = layout.1
            guard let record = image.read(at: 16 * sectorSize + dataOffset + 156, count: 34) else { return nil }
            let bytes = [UInt8](record)
            rootExtent = Self.little(bytes, 2)
            rootLength = Self.little(bytes, 10)
        }

        private static func little(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }

        private func sectors(from extent: UInt32, length: Int) -> Data {
            var result = Data()
            var sector = UInt64(extent)
            while result.count < length {
                guard let chunk = image.read(at: sector * sectorSize + dataOffset, count: min(2048, length - result.count)) else { break }
                result.append(chunk)
                sector += 1
            }
            return result.prefix(length)
        }

        func file(named name: String) -> Data? {
            let directory = [UInt8](sectors(from: rootExtent, length: Int(min(rootLength, 1 << 20))))
            var offset = 0
            while offset < directory.count {
                let length = Int(directory[offset])
                if length == 0 {
                    // Records never cross a sector; skip to the next one.
                    offset = (offset / 2048 + 1) * 2048
                    continue
                }
                guard offset + 33 < directory.count else { break }
                let nameLength = Int(directory[offset + 32])
                if offset + 33 + nameLength <= directory.count {
                    let entry = String(decoding: directory[(offset + 33)..<(offset + 33 + nameLength)], as: UTF8.self)
                    if entry.uppercased().split(separator: ";").first.map(String.init) == name {
                        let size = Int(Self.little(directory, offset + 10))
                        return sectors(from: Self.little(directory, offset + 2), length: min(size, 1 << 16))
                    }
                }
                offset += length
            }
            return nil
        }
    }

    // MARK: Database

    /// Checksum or serial to game name for one system, downloaded once and cached for 30 days.
    private func index(for system: GameSystem, path: String) async -> [String: String] {
        if let cached = indexes[system] { return cached }
        let fm = FileManager.default
        let folder = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("GameIndex", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(system.rawValue + ".json")

        if let modified = (try? fm.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < 30 * 86_400,
           let data = try? Data(contentsOf: file), let index = try? JSONDecoder().decode([String: String].self, from: data) {
            indexes[system] = index
            return index
        }

        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://raw.githubusercontent.com/libretro/libretro-database/master/\(encoded)"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [:] }
        let index = Self.parse(String(decoding: data, as: UTF8.self))
        indexes[system] = index
        if let encodedIndex = try? JSONEncoder().encode(index) { try? encodedIndex.write(to: file) }
        return index
    }

    /// Reads a clrmamepro DAT: each `game (` block has a name and one or more `crc` and `serial` values.
    static func parse(_ text: String) -> [String: String] {
        var index: [String: String] = [:]
        var name: String?

        func quoted(after marker: String, in line: Substring) -> String? {
            guard let start = line.range(of: marker)?.upperBound,
                  let end = line[start...].firstIndex(of: "\"") else { return nil }
            return String(line[start..<end])
        }

        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.drop { $0 == "\t" || $0 == " " }
            if line.hasPrefix("game (") {
                name = nil
                continue
            }
            if name == nil, line.hasPrefix("name \"") || line.hasPrefix("comment \"") {
                name = quoted(after: "\"", in: line)
                continue
            }
            guard let name else { continue }
            if let range = line.range(of: " crc ") {
                let crc = line[range.upperBound...].prefix(8).uppercased()
                if crc.count == 8, index[crc] == nil { index[crc] = name }
            }
            if let serial = quoted(after: "serial \"", in: line) {
                let key = normalizedSerial(serial)
                if !key.isEmpty, index[key] == nil { index[key] = name }
            }
        }
        return index
    }
}
