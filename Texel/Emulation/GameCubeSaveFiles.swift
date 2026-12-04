import CryptoKit
import Foundation
import zlib

/// The disc header identifies saves even if the player renamed either the disc or the GCI.
struct GameCubeDiscHeader {
    let gameID: String
    let revision: UInt8
    let number: Int
    let region: GameCubeSaveFiles.Region?

    init?(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            guard (try? file.seek(toOffset: offset)) != nil else { return nil }
            return try? file.read(upToCount: count)
        }

        let data: Data?
        switch ext {
        case "iso", "gcm": data = read(0, 0x45c)
        case "rvz", "wia": data = read(0x58, 0x80) // Both retain the original disc header uncompressed.
        case "ciso":
            guard let table = read(0, 9), table.count == 9, table.starts(with: "CISO".utf8), table[8] == 1 else { return nil }
            data = read(0x8000, 0x45c)
        case "gcz": data = Self.gczHeader(read)
        default: return nil
        }
        guard let data, data.count >= 32, data[28..<32].elementsEqual([0xc2, 0x33, 0x9f, 0x3d]),
              data.prefix(6).allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { return nil }
        gameID = String(decoding: data.prefix(6), as: UTF8.self)
        number = Int(data[6])
        revision = data[7]
        // Dolphin uses the BI2 region word, which can differ from the letter in the game ID.
        let code = data.count >= 0x45c ? data[0x458..<0x45c].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } : nil
        switch code {
        case 0, 3: region = .japan
        case 1: region = .usa
        case 2: region = .europe
        default: region = nil
        }
    }

    private static func gczHeader(_ read: (UInt64, Int) -> Data?) -> Data? {
        guard let header = read(0, 40), header.count == 40, header.prefix(4).elementsEqual([0x0b, 0xb1, 0x0b, 0xb1]) else { return nil }
        func little(_ data: Data.SubSequence) -> UInt64 { data.reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        let blocks = little(header[28..<32]), compressedSize = little(header[8..<16])
        guard blocks > 0 else { return nil }
        let pointer = little(header[32..<40]), flag: UInt64 = 1 << 63
        let start = pointer & ~flag, dataStart = 32 + blocks * 12
        guard start < compressedSize else { return nil }
        let end: UInt64
        if blocks == 1 { end = compressedSize }
        else {
            guard let next = read(40, 8), next.count == 8 else { return nil }
            end = little(next[...]) & ~flag
        }
        guard end > start, end <= compressedSize, start <= UInt64.max - dataStart else { return nil }
        let wanted = min(Int(little(header[24..<28])), 0x45c)
        guard wanted >= 32 else { return nil }
        if pointer & flag != 0 { return read(dataStart + start, min(wanted, Int(clamping: end - start))) }
        // Only inflate the header of block zero. Never allocate from an untrusted block size.
        guard let input = read(dataStart + start, Int(min(end - start, 64 << 10))), !input.isEmpty else { return nil }
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var output = Data(count: wanted)
        let success = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { bytes in
                stream.next_in = UnsafeMutablePointer(mutating: bytes.bindMemory(to: Bytef.self).baseAddress!)
                stream.avail_in = uInt(bytes.count)
                stream.next_out = out.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(out.count)
                let result = inflate(&stream, Z_NO_FLUSH)
                return (result == Z_OK || result == Z_STREAM_END) && stream.avail_out == 0
            }
        }
        return success ? output : nil
    }
}

struct GameCubeSaveFiles {
    enum Region: String, CaseIterable { case usa = "USA", japan = "JAP", europe = "EUR" }
    enum Slot: String, CaseIterable { case a = "Card A", b = "Card B" }
    struct Location: Hashable {
        let region: Region
        let slot: Slot
        var label: String { "\(region.rawValue) · \(slot.rawValue)" }
    }

    struct Entry: Identifiable {
        let file: URL
        let location: Location
        fileprivate let nameBytes: Data
        let name: String
        var id: URL { file }
    }

    struct Import {
        fileprivate let bytes: Data
        fileprivate let destination: Location
        fileprivate let existing: URL?
        fileprivate let previousDigest: SHA256.Digest?
        var replacesSave: Bool { existing != nil }
    }

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message.localized }
    }

    let title: GameCubeDiscHeader
    let support: URL
    private let fm = FileManager.default
    private static let writeLock = NSLock()
    private static let maxBytes = 64 + 2043 * 8192 // Maximum blocks accepted by Dolphin's GCI folder.
    init?(disc: URL, support: URL) {
        let header: GameCubeDiscHeader?
        if disc.pathExtension.lowercased() == "m3u" {
            guard let files = try? DiscFiles.companions(of: disc) else { return nil }
            let discs = files.filter { $0.pathExtension.lowercased() != "m3u" }
            guard let first = discs.first, let initial = GameCubeDiscHeader(first),
                  discs.dropFirst().allSatisfy({ GameCubeDiscHeader($0)?.gameID == initial.gameID }) else { return nil }
            header = initial
        } else { header = GameCubeDiscHeader(disc) }
        guard let header else { return nil }
        self.title = header
        self.support = support
    }

    var suggestedRegion: Region {
        if let region = title.region { return region }
        switch title.gameID.dropFirst(3).first {
        case "J", "K", "W": return .japan
        case "D", "F", "H", "I", "L", "M", "P", "R", "S", "U", "X", "Y": return .europe
        default: return .usa
        }
    }

    private func directory(_ location: Location, create: Bool) throws -> URL {
        var url = support
        for component in ["System", "User", "GC", location.region.rawValue, location.slot.rawValue] {
            url.appendPathComponent(component, isDirectory: true)
            // File attributes also detect a broken symlink that fileExists would overlook.
            if let attributes = try? fm.attributesOfItem(atPath: url.path) {
                guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                    throw Problem("The GameCube memory card path is not a directory.")
                }
            } else if create { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        }
        return url
    }

    private func entry(file: URL, location: Location) throws -> Entry? {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              size >= 64, size <= Self.maxBytes else { return nil }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 64) else { return nil }
        return parse(header, size: size, file: file, location: location)
    }

    private func parse(_ header: Data, size: Int, file: URL, location: Location) -> Entry? {
        guard header.count >= 64, header.prefix(6).elementsEqual(title.gameID.utf8) else { return nil }
        let blocks = Int(header[56]) << 8 | Int(header[57])
        guard (1...2043).contains(blocks), size == 64 + blocks * 8192 else { return nil }
        let name = Data(header[8..<40].prefix(while: { $0 != 0 }))
        guard !name.isEmpty else { return nil }
        let text = String(data: name, encoding: .shiftJIS) ?? name.map { String(format: "%02X", $0) }.joined()
        return Entry(file: file, location: location, nameBytes: name, name: text)
    }

    private func entries(in location: Location) throws -> [Entry] {
        let url = try directory(location, create: false)
        guard fm.fileExists(atPath: url.path) else { return [] }
        let files = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey], options: .skipsHiddenFiles)
        return try files.filter { $0.pathExtension.lowercased() == "gci" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try entry(file: $0, location: location) }
    }

    func entries() throws -> [Entry] {
        try Region.allCases.flatMap { region in
            try Slot.allCases.flatMap { try entries(in: Location(region: region, slot: $0)) }
        }
    }

    private func contents(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: Self.maxBytes + 1), bytes.count <= Self.maxBytes else {
            throw Problem("The GameCube save is too large.")
        }
        return bytes
    }

    func prepare(_ source: URL, into location: Location) throws -> Import {
        guard source.pathExtension.lowercased() == "gci", let imported = try entry(file: source, location: location) else {
            throw Problem(String(format: "Choose a valid .gci save for %@.".localized, String(title.gameID)))
        }
        let bytes = try contents(source)
        guard parse(bytes, size: bytes.count, file: source, location: location)?.nameBytes == imported.nameBytes else {
            throw Problem("The selected save changed. Choose it again.")
        }
        let matches = try entries(in: location).filter { $0.nameBytes == imported.nameBytes }
        guard matches.count <= 1 else { throw Problem("This card contains duplicate copies of this save.") }
        let existing = matches.first?.file
        return Import(bytes: bytes, destination: location, existing: existing,
                      previousDigest: try existing.map { SHA256.hash(data: try contents($0)) })
    }

    func install(_ prepared: Import, replacing: Bool) throws {
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        let location = prepared.destination
        let folder = try directory(location, create: true)
        guard let incoming = parse(prepared.bytes, size: prepared.bytes.count, file: folder, location: location) else {
            throw Problem("This save belongs to a different game.")
        }
        let matches = try entries(in: location).filter { $0.nameBytes == incoming.nameBytes }
        if let existing = prepared.existing {
            guard replacing, matches.count == 1, matches[0].file == existing,
                  SHA256.hash(data: try contents(existing)) == prepared.previousDigest else {
                throw Problem("The destination save changed. Choose it again before replacing it.")
            }
            try prepared.bytes.write(to: existing, options: .atomic)
        } else {
            guard matches.isEmpty else { throw Problem("A matching save appeared. Choose the file again to replace it.") }
            let safeName = incoming.name.unicodeScalars.map {
                CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) ? String($0) : "_"
            }.joined()
            let stem = "\(title.gameID.suffix(2))-\(title.gameID.prefix(4))-\(safeName)"
            var target = folder.appendingPathComponent(stem + ".gci")
            if (try? fm.attributesOfItem(atPath: target.path)) != nil {
                target = folder.appendingPathComponent(stem + "-" + UUID().uuidString + ".gci")
            }
            let temp = folder.appendingPathComponent(".gci-" + UUID().uuidString)
            defer { try? fm.removeItem(at: temp) }
            try prepared.bytes.write(to: temp, options: .withoutOverwriting)
            try fm.moveItem(at: temp, to: target)
        }
    }

    func export(_ selected: Entry, into folder: URL) throws -> URL {
        guard let item = try entries(in: selected.location).first(where: { $0.id == selected.id && $0.nameBytes == selected.nameBytes }) else {
            throw Problem("The GameCube save changed. Choose it again.")
        }
        let target = folder.appendingPathComponent(item.file.lastPathComponent)
        let bytes = try contents(item.file)
        guard parse(bytes, size: bytes.count, file: item.file, location: item.location)?.nameBytes == selected.nameBytes else {
            throw Problem("The GameCube save changed. Choose it again.")
        }
        try bytes.write(to: target, options: .withoutOverwriting)
        return target
    }
}
