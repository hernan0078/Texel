import Foundation

/// Games Texel has been tested with (bundled compatibility.json, kept in step with the Notion "Texel Game Support"
/// database and the website's list). A game in the player's library is matched by its own ID: the cartridge
/// checksum, the disc serial (Wii and GameCube by the first three characters, so every region matches), or the title
/// ID; when the list has no ID for a game, or the ID differs (another region), by its title.
struct GameCompatibility: Decodable, Equatable {
    enum Status: String, Decodable { case works, issues }

    let title: String
    let system: GameSystem
    let ids: [String]
    let status: Status
    /// Device name → short result ("60 fps"), in the order the list gives them.
    let devices: [(device: String, result: String)]
    let note: String?
    /// What players told us (the report email or the website form), kept apart from our own tests.
    let reports: [Report]

    struct Report: Decodable, Equatable {
        let device: String
        let result: String
    }

    static func == (a: Self, b: Self) -> Bool { a.title == b.title && a.system == b.system }

    private enum Keys: String, CodingKey { case title, system, ids, status, devices, note, reports }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        title = try c.decode(String.self, forKey: .title)
        system = try c.decode(GameSystem.self, forKey: .system)
        ids = try c.decodeIfPresent([String].self, forKey: .ids) ?? []
        status = try c.decode(Status.self, forKey: .status)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        reports = try c.decodeIfPresent([Report].self, forKey: .reports) ?? []
        // Keep the file's order: decode the object as ordered pairs.
        let raw = try c.decodeIfPresent(OrderedPairs.self, forKey: .devices)
        devices = raw?.pairs ?? []
    }

    private struct OrderedPairs: Decodable {
        let pairs: [(String, String)]
        struct Key: CodingKey {
            let stringValue: String
            init?(stringValue: String) { self.stringValue = stringValue }
            var intValue: Int? { nil }
            init?(intValue: Int) { nil }
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            pairs = try c.allKeys.map { ($0.stringValue, try c.decode(String.self, forKey: $0)) }
                .sorted { Self.rank($0.0) < Self.rank($1.0) }
        }
        /// Newest and most-tested iPhone first.
        static func rank(_ device: String) -> Int {
            ["iPhone 18 Pro", "iPhone Air", "iPhone Duo"].firstIndex(of: device) ?? 99
        }
    }

    // MARK: The list

    static let all: [GameCompatibility] = {
        struct File: Decodable { let games: [GameCompatibility] }
        guard let url = Bundle.main.url(forResource: "compatibility", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode(File.self, from: data).games) ?? []
    }()

    /// The game's own IDs, the way the list writes them. Reads the file, so call it off the main thread.
    static func ids(of file: URL, system: GameSystem) -> [String] {
        switch system {
        case .nes, .snes, .genesis, .gb, .gbc, .gba, .n64, .nds:
            return GameIdentifier.checksums(of: file, system: system)
        case .ps1, .ps2, .psp, .dreamcast:
            return GameIdentifier.serial(primary: file, extras: [], system: system).map { [GameIdentifier.normalizedSerial($0)] } ?? []
        case .gamecube, .wii:
            // The six-character disc ID; the list keeps its first three (the game, any region).
            return GameIdentifier.serial(primary: file, extras: [], system: system).map { [String(GameIdentifier.normalizedSerial($0).prefix(3))] } ?? []
        case .n3ds:
            return N3DSPackage.titleID(of: file).map { [String(format: "%016llX", $0)] } ?? []
        case .nintendoSwitch:
            return SwitchPackage.titleID(of: file).map { [String(format: "%016llX", $0)] } ?? []
        case .vita:
            return VitaContent.at(file).map { [$0.titleID] } ?? []
        case .wiiu:
            return []
        }
    }

    /// The list's entry for a game, by ID first and then by title.
    static func match(system: GameSystem, ids: [String], titles: [String], in list: [GameCompatibility] = all) -> GameCompatibility? {
        let candidates = list.filter { $0.system == system }
        let wanted = Set(ids.map { $0.uppercased() })
        if let byID = candidates.first(where: { !Set($0.ids.map { $0.uppercased() }).isDisjoint(with: wanted) }) { return byID }
        let names = Set(titles.map(normalized).filter { !$0.isEmpty })
        return candidates.first { names.contains(normalized($0.title)) }
    }

    /// Letters and digits only, lowercased, without a leading "the" or a region tag, so "Mario Kart Wii (USA)" and
    /// "mario kart wii" match.
    static func normalized(_ title: String) -> String {
        var text = title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression).lowercased()
        if text.hasPrefix("the ") { text.removeFirst(4) }
        return text.filter { $0.isLetter || $0.isNumber }
    }
}
