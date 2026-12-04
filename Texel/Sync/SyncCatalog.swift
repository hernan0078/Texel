import CryptoKit
import Foundation

struct SyncProblem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message.localized }
}

struct SyncBlob: Codable, Equatable {
    var hash: String
    var size: Int64

    static func read(_ url: URL) throws -> SyncBlob {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var size: Int64 = 0
        while true {
            try Task.checkCancellation()
            let data = try autoreleasepool { try file.read(upToCount: 1 << 20) ?? Data() }
            if data.isEmpty { break }
            hash.update(data: data)
            size += Int64(data.count)
        }
        return SyncBlob(hash: hex(hash.finalize()), size: size)
    }

    static func hex(_ hash: SHA256.Digest) -> String { hash.map { String(format: "%02x", $0) }.joined() }

    static func validTotal(_ blobs: Dictionary<String, Self>.Values) -> Bool {
        var total: Int64 = 0
        for blob in blobs {
            let next = total.addingReportingOverflow(blob.size)
            guard blob.size >= 0, !next.overflow else { return false }
            total = next.partialValue
        }
        return true
    }

    var valid: Bool {
        size >= 0 && hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct SyncedGame: Codable, Equatable {
    let title: String
    let system: String
    let launch: String
    let files: [String: SyncBlob]
    var copyID: UUID?

    /// Flycast uses the launch filename for a Dreamcast ELF, which has no disc product number.
    var dreamcastELFName: String? {
        guard system == GameSystem.dreamcast.rawValue, files.count == 1 else { return nil }
        let url = URL(fileURLWithPath: launch)
        guard url.pathExtension.lowercased() == "elf" else { return nil }
        return url.deletingPathExtension().lastPathComponent
    }

    /// A second import can have another library UUID, folder name, or single-ROM filename.
    var key: String {
        var hash = SHA256()
        func append(_ value: String) { hash.update(data: Data(value.utf8)); hash.update(data: Data([0])) }
        append(system)
        if let copyID { append("copy"); append(copyID.uuidString) }
        for path in files.keys.sorted() {
            if files.count > 1 { append(path); append(path == launch ? "launch" : "file") }
            append(files[path]!.hash)
        }
        return SyncBlob.hex(hash.finalize())
    }

    static func safePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && !path.contains("\\") && !path.utf8.contains(0)
            && parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= 255 }
    }

    func validate(key: String) throws {
        let normalized = Set(files.keys.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        guard !title.isEmpty, files[launch] != nil, normalized.count == files.count, SyncBlob.validTotal(files.values),
              files.allSatisfy({ Self.safePath($0.key) && $0.value.valid }), self.key == key else {
            throw SyncProblem("The cloud library contains an invalid game.")
        }
        for path in normalized {
            var parts = path.split(separator: "/")
            while parts.count > 1 {
                parts.removeLast()
                if normalized.contains(parts.joined(separator: "/")) { throw SyncProblem("Two game files use the same path.") }
            }
        }
    }
}

/// Each device publishes its own catalog. A clock records which edits the player had actually seen.
/// Wall-clock time is only used to label choices and order slots in the emulator.
struct SaveRevision: Codable, Equatable, Identifiable {
    var id: UUID
    var writer: UUID
    var deviceName: String
    var clock: [UUID: UInt64]
    var date: Date
    var files: [String: SyncBlob] // Empty for a deleted slot.

    func includes(_ other: SaveRevision) -> Bool {
        other.clock.allSatisfy { clock[$0.key, default: 0] >= $0.value }
    }

    static func joinedClock(_ versions: [Self]) -> [UUID: UInt64] {
        var result: [UUID: UInt64] = [:]
        for version in versions {
            for (device, tick) in version.clock { result[device] = max(result[device, default: 0], tick) }
        }
        return result
    }

    static func heads(_ versions: [Self]) -> [Self] {
        versions.filter { v in !versions.contains { $0.id != v.id && $0.includes(v) && !v.includes($0) } }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }
}

struct SyncCatalog: Codable, Equatable {
    var format = 1
    var generation: UInt64 = 0
    let writer: UUID
    var games: [String: SyncedGame] = [:]
    var saves: [String: [String: SaveRevision]] = [:]
    var name: String { "device-\(writer.uuidString).json" }
    var miiCatalogName: String { "wii-miis-\(writer.uuidString).json" }
    var miis: SaveRevision? { saves[SyncSlot.consoleKey]?[SyncSlot.wiiMiis] }
    var extdataName: String { "3ds-extdata-\(writer.uuidString).json" }
    var extdata: [String: SaveRevision] { saves[SyncSlot.consoleKey, default: [:]].filter { SyncSlot.is3DSExtdata($0.key) } }

    func extdataCatalog(generation: UInt64) -> Self {
        var result = Self(writer: writer)
        result.generation = generation
        result.saves = [SyncSlot.consoleKey: extdata]
        return result
    }

    var ordinary: Self {
        var result = withoutMiis
        let slots = result.saves[SyncSlot.consoleKey]?.filter { !SyncSlot.is3DSExtdata($0.key) }
        result.saves[SyncSlot.consoleKey] = slots?.isEmpty == true ? nil : slots
        return result
    }

    var withoutMiis: Self {
        guard miis != nil else { return self }
        var copy = self
        if copy.saves[SyncSlot.consoleKey]?.removeValue(forKey: SyncSlot.wiiMiis) != nil,
           copy.saves[SyncSlot.consoleKey]?.isEmpty == true { copy.saves[SyncSlot.consoleKey] = nil }
        return copy
    }

    init(miis revision: SaveRevision) {
        self.init(writer: revision.writer)
        generation = revision.clock[writer, default: 0]
        saves = [SyncSlot.consoleKey: [SyncSlot.wiiMiis: revision]]
    }

    func isNewer(than other: Self?) throws -> Bool {
        guard let other else { return true }
        if generation == other.generation, self != other {
            throw SyncProblem("The cloud provider returned conflicting catalogs for one device.")
        }
        return generation > other.generation
    }

    // Older v1 readers reject unfamiliar entries in saves, but skip unfamiliar top-level fields.
    // Inside the sync engine, Mii data uses the same conflict and blob-retirement logic as any save.
    private struct Wire: Codable {
        let format: Int
        let generation: UInt64
        let writer: UUID
        let games: [String: SyncedGame]
        let saves: [String: [String: SaveRevision]]
        let wiiMiis: SaveRevision?
    }

    init(writer: UUID) { self.writer = writer }

    init(from decoder: Decoder) throws {
        let wire = try Wire(from: decoder)
        format = wire.format
        generation = wire.generation
        writer = wire.writer
        games = wire.games
        saves = wire.saves
        if let miis = wire.wiiMiis {
            guard saves[SyncSlot.consoleKey]?[SyncSlot.wiiMiis] == nil else {
                throw SyncProblem("The cloud library contains duplicate Wii Mii data.")
            }
            saves[SyncSlot.consoleKey, default: [:]][SyncSlot.wiiMiis] = miis
        }
    }

    func encode(to encoder: Encoder) throws {
        var legacySaves = saves
        let miis = legacySaves[SyncSlot.consoleKey]?.removeValue(forKey: SyncSlot.wiiMiis)
        try Wire(format: format, generation: generation, writer: writer, games: games, saves: legacySaves,
                 wiiMiis: miis).encode(to: encoder)
    }

    func validate(named name: String) throws {
        guard format == 1, generation < UInt64.max else { throw SyncProblem("This cloud library needs a different version of Texel.") }
        if name == miiCatalogName {
            guard let miis, self == Self(miis: miis) else { throw SyncProblem("The cloud library contains an invalid Wii Mii catalog.") }
        } else if name == extdataName {
            guard !extdata.isEmpty, generation > 0, self == extdataCatalog(generation: generation) else {
                throw SyncProblem("The cloud library contains an invalid Nintendo 3DS extra data catalog.")
            }
        } else if name != self.name || !extdata.isEmpty { throw SyncProblem("The cloud catalog has the wrong device name.") }
        for (key, game) in games { try game.validate(key: key) }
        for (key, slots) in saves {
            guard games[key] != nil || key == SyncSlot.consoleKey else { throw SyncProblem("A cloud save has no game.") }
            for (slot, v) in slots {
                guard v.writer == writer, v.clock[writer, default: 0] > 0,
                      v.clock.values.allSatisfy({ $0 > 0 && $0 < UInt64.max }),
                      SyncBlob.validTotal(v.files.values), v.files.values.allSatisfy(\.valid), SyncSlot.valid(slot, files: v.files, game: key) else {
                    throw SyncProblem("The cloud library contains an invalid save slot.")
                }
            }
        }
    }
}

enum SyncSlot {
    static let consoleKey = "console-saves"
    static let wiiMiis = "wii-miis/RFL_DB.dat"
    static func is3DSExtdata(_ slot: String) -> Bool { slot.hasPrefix("3ds-extdata/") }
    static func isExtdataFile(_ path: String) -> Bool {
        SyncedGame.safePath(path) && (["metadata", "icon"].contains(path) || path.hasPrefix("user/") || path.hasPrefix("boss/"))
    }

    static func isState(_ name: String) -> Bool {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "manual" || parts[0] == "auto",
              let index = Int(parts[1]), index >= 0 else { return false }
        return String(index) == parts[1]
    }

    static func valid(_ name: String, files: [String: SyncBlob], game: String) -> Bool {
        let rules = game == consoleKey ? ConsoleSave.rules : ConsoleSave.gameRules()
        if let location = ConsoleSave.location(name, in: rules) {
            if is3DSExtdata(name) { return files.keys.allSatisfy(isExtdataFile) }
            return location.rule.singleFile ? files.isEmpty || Set(files.keys) == ["save"] : files.keys.allSatisfy(SyncedGame.safePath)
        }
        guard game != consoleKey else { return false }
        if name == "battery" { return files.isEmpty || Set(files.keys) == ["sav"] }
        return isState(name) && (files.isEmpty || (files["state"]?.size ?? 0 > 0 && Set(files.keys).isSubset(of: ["state", "png"])))
    }

    static func title(_ name: String) -> String {
        if let (rule, relative) = ConsoleSave.location(name, in: ConsoleSave.rules + ConsoleSave.gameRules()) {
            let parts = relative.components(separatedBy: "/")
            return rule.title.localized + " · " + (parts.last == "data" && parts.count >= 2 ? parts[parts.count - 2] : parts.last!)
        }
        if name == "battery" { return "Battery save".localized }
        if name.hasPrefix("manual-") { return String(format: "Save slot %@".localized, String(name.dropFirst("manual-".count))) }
        if name.hasPrefix("auto-") { return String(format: "Auto save %@".localized, String(name.dropFirst("auto-".count))) }
        return name
    }
}

struct SyncConflict: Identifiable {
    let game: String
    let slot: String
    let title: String
    let versions: [SaveRevision]
    var id: String { game + "/" + slot }
    var heads: Set<UUID> { Set(versions.map(\.id)) }
}

struct SyncChoice {
    let conflict: SyncConflict
    let versionID: UUID
}
