import Foundation

/// Seeds for 3DS games that use seed crypto (many eShop games). The decryptor reads them from seeddb.bin: a 16-byte
/// header holding the count, then 32 bytes per seed (title ID, little-endian; the 16-byte seed; 8 bytes of padding).
/// Players often have a game's seed as a single 16-byte file named after the title ID ("00040000001BEF00.dat", as
/// GodMode9 and seed tools save it); Texel adds those to seeddb.bin, and merges whole seeddb.bin files too.
enum N3DSSeeds {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The title ID a single-seed file is named after, or nil when the file isn't one (16 bytes, named with 16 hex
    /// digits and .dat or .bin).
    static func singleSeedTitleID(_ url: URL) -> UInt64? {
        let ext = url.pathExtension.lowercased()
        let stem = url.deletingPathExtension().lastPathComponent
        guard ["dat", "bin"].contains(ext), stem.count == 16, let id = UInt64(stem, radix: 16),
              (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 16 else { return nil }
        return id
    }

    /// The seeds in a seeddb.bin, by title ID. Throws when `data` isn't one.
    static func parse(_ data: Data) throws -> [UInt64: Data] {
        let bytes = [UInt8](data)
        guard bytes.count >= 16 else { throw Failure(message: "That file isn't a seeddb.bin.".localized) }
        let count = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
        guard count > 0, count <= 1 << 20, bytes.count >= 16 + count * 32 else {
            throw Failure(message: "That file isn't a seeddb.bin.".localized)
        }
        var seeds: [UInt64: Data] = [:]
        for index in 0..<count {
            let offset = 16 + index * 32
            let id = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
            seeds[id] = Data(bytes[(offset + 8)..<(offset + 24)])
        }
        return seeds
    }

    static func serialize(_ seeds: [UInt64: Data]) -> Data {
        var out = Data(count: 16)
        let count = UInt32(seeds.count)
        for i in 0..<4 { out[i] = UInt8(truncatingIfNeeded: count >> (8 * UInt32(i))) }
        for (id, seed) in seeds.sorted(by: { $0.key < $1.key }) {
            for i in 0..<8 { out.append(UInt8(truncatingIfNeeded: id >> (8 * UInt64(i)))) }
            out.append(seed.prefix(16))
            out.append(Data(count: 8))
        }
        return out
    }

    /// Adds seeds to the database at `database`, replacing any for the same titles. Returns how many it added.
    @discardableResult
    static func merge(_ incoming: [UInt64: Data], into database: URL) throws -> Int {
        let fm = FileManager.default
        var seeds = (try? Data(contentsOf: database)).flatMap { try? parse($0) } ?? [:]
        for (id, seed) in incoming where seed.count == 16 { seeds[id] = seed }
        try fm.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try serialize(seeds).write(to: database, options: .atomic)
        return incoming.count
    }

    /// Adds the seed in a single-seed file or every seed in a seeddb.bin. Returns the title IDs added.
    @discardableResult
    static func add(from url: URL, to database: URL) throws -> [UInt64] {
        if let id = singleSeedTitleID(url) {
            try merge([id: try Data(contentsOf: url)], into: database)
            return [id]
        }
        let seeds = try parse(try Data(contentsOf: url))
        try merge(seeds, into: database)
        return Array(seeds.keys)
    }
}
