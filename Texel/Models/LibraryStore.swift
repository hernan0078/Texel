import Foundation
import Observation

/// The game library: a JSON index in Application Support plus one folder per game in Documents/Games.
@Observable
final class LibraryStore {
    private(set) var games: [Game] = []

    @ObservationIgnored private let fm = FileManager.default
    @ObservationIgnored private let documents: URL
    @ObservationIgnored private let support: URL
    @ObservationIgnored private var requestedGridArt: Set<Game.ID> = []
    @ObservationIgnored private var pendingGridArt: [Game.ID] = []

    var gamesDirectory: URL {
        let url = documents.appendingPathComponent("Games", isDirectory: true)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var indexURL: URL {
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("library.json")
    }

    init(documents: URL = LibraryStore.defaultDocuments, support: URL = LibraryStore.defaultSupport) {
        self.documents = documents
        self.support = support
        load()
        #if DEBUG
        if ScreenshotMode.isOn { ScreenshotMode.seed(self) }
        #endif
        if ProcessInfo.processInfo.arguments.contains("-seedDemoLibrary"), games.isEmpty {
            seedDemo()
        }
    }

    /// The player's library, or in screenshot mode (debug builds) a separate one that leaves theirs alone.
    static var defaultDocuments: URL {
        #if DEBUG
        if ScreenshotMode.isOn { return ScreenshotMode.documents }
        #endif
        return .documentsDirectory
    }

    static var defaultSupport: URL {
        #if DEBUG
        if ScreenshotMode.isOn { return ScreenshotMode.support }
        #endif
        return .applicationSupportDirectory
    }

    // MARK: Queries

    var systemsInLibrary: [GameSystem] {
        let present = Set(games.map(\.system))
        return GameSystem.allCases.filter(present.contains)
    }

    /// Play history leads the shelf. Unplayed favorites and recent imports fill any open places.
    func quickPlayGames(in system: GameSystem? = nil) -> [Game] {
        let ranked = games.filter { system == nil || $0.system == system }.sorted { left, right in
            if left.lastPlayedAt != right.lastPlayedAt {
                return (left.lastPlayedAt ?? .distantPast) > (right.lastPlayedAt ?? .distantPast)
            }
            if left.lastPlayedAt == nil, left.isFavorite != right.isFavorite { return left.isFavorite }
            if left.addedAt != right.addedAt { return left.addedAt > right.addedAt }
            return left.title.localizedStandardCompare(right.title) == .orderedAscending
        }
        return Array(ranked.prefix(6))
    }

    func games(in system: GameSystem?, matching query: String = "") -> [Game] {
        games
            .filter { system == nil || $0.system == system }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func fileURL(for game: Game) -> URL {
        gamesDirectory.appendingPathComponent(game.folder, isDirectory: true).appendingPathComponent(game.fileName)
    }

    // MARK: Mutations

    func add(_ new: [Game]) {
        games.append(contentsOf: new)
        save()
        NotificationCenter.default.post(name: .texelLibraryContentsChanged, object: self)
    }

    /// Publish the library entry only after the complete ROM folder has arrived.
    @MainActor
    func installSyncedGame(_ entry: SyncedGame, from staging: URL, reusing previousID: UUID?) throws -> Game {
        guard let system = GameSystem(rawValue: entry.system) else { throw SyncProblem("Update Texel to open this console's games.") }
        let primary = staging.appendingPathComponent(entry.launch)
        if DiscFiles.isDescriptor(primary) { _ = try DiscFiles.companions(of: primary) }
        let size = entry.files.values.reduce(Int64(0)) { $0 + $1.size }
        var game = Game(title: entry.title, system: system, folder: UUID().uuidString, fileName: entry.launch, sizeBytes: size)
        game.syncCopyID = entry.copyID
        if let previousID, !games.contains(where: { $0.id == previousID }) { game.id = previousID }
        let destination = gamesDirectory.appendingPathComponent(game.folder, isDirectory: true)
        try fm.moveItem(at: staging, to: destination)
        do {
            try writeIndex(games + [game])
            games.append(game)
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
        return game
    }

    @MainActor
    func markSyncCopy(_ copyID: UUID, for id: UUID) throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
        var updated = games
        updated[index].syncCopyID = copyID
        try writeIndex(updated)
        games = updated
    }

    func delete(_ game: Game) {
        CoverFiles.removeAll(for: game.id)
        if !game.isDemo {
            try? fm.removeItem(at: gamesDirectory.appendingPathComponent(game.folder, isDirectory: true))
        }
        games.removeAll { $0.id == game.id }
        save()
        NotificationCenter.default.post(name: .texelLibraryContentsChanged, object: self)
    }

    func toggleFavorite(_ game: Game) {
        update(game) { $0.isFavorite.toggle() }
    }

    /// Points a game at another file in its folder, e.g. the decrypted .cxi a .cia became (`N3DSDecryption`).
    func replaceLaunchFile(of game: Game, with fileName: String) {
        update(game) { entry in
            entry.fileName = fileName
            let url = gamesDirectory.appendingPathComponent(entry.folder, isDirectory: true).appendingPathComponent(fileName)
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { entry.sizeBytes = Int64(size) }
        }
        NotificationCenter.default.post(name: .texelLibraryContentsChanged, object: self)
    }

    func markPlayed(_ game: Game) {
        update(game) { $0.lastPlayedAt = Date() }
    }

    /// Stores JPEG data as one kind of artwork for a game.
    @discardableResult
    func setArt(_ data: Data, kind: ArtKind, for id: Game.ID) -> Bool {
        guard let index = games.firstIndex(where: { $0.id == id }) else { return false }
        do {
            try data.write(to: CoverFiles.url(for: id, kind: kind), options: .atomic)
            games[index].coverUpdatedAt = Date()
            save()
            return true
        } catch { return false }
    }

    func removeArt(for game: Game) {
        CoverFiles.removeAll(for: game.id)
        update(game) { $0.coverUpdatedAt = nil }
    }

    /// Fetches every kind of artwork for one game. Returns how many kinds were found.
    @discardableResult
    func fetchArt(for game: Game) async -> Int {
        let art = await CoverArt.shared.fetchAll(
            originalName: game.originalName ?? game.title, title: game.title, system: game.system)
        for (kind, data) in art { setArt(data, kind: kind, for: game.id) }
        let own = packageArt(for: game).filter { art[$0.key] == nil && !CoverFiles.has($0.key, for: game.id) }
        for (kind, data) in own { setArt(data, kind: kind, for: game.id) }
        return art.count + own.count
    }

    /// Artwork inside the game's own files, used for the kinds no catalog has: a Vita game's icon and LiveArea
    /// background. Box scans for most Vita games aren't in any database.
    func packageArt(for game: Game) -> [ArtKind: Data] {
        guard game.system == .vita, !game.isDemo, !ScreenshotMode.isOn else { return [:] }
        return VitaContent.packageArt(for: fileURL(for: game))
    }

    /// Fetches artwork again for every game. Returns how many games got at least one image.
    func refreshAllArt() async -> Int {
        var found = 0
        for game in games where !game.isDemo {
            if await fetchArt(for: game) > 0 { found += 1 }
        }
        return found
    }

    /// Visible mixed-library tiles share one serial queue. A missing catalog match is tried once per session.
    @MainActor
    func prepareGridArt(for game: Game, preferring kind: ArtKind) {
        guard kind == .wide || kind == .portrait, !game.isDemo, game.coverUpdatedAt != nil,
              !requestedGridArt.contains(game.id), !CoverFiles.has(kind, for: game.id),
              SteamGridDB.key != nil else { return }
        requestedGridArt.insert(game.id)
        pendingGridArt.append(game.id)
        guard pendingGridArt.count == 1 else { return }
        Task {
            while let id = pendingGridArt.first {
                if let current = games.first(where: { $0.id == id }), current.coverUpdatedAt != nil {
                    _ = await fetchMissingArt(for: current, kinds: [.wide, .portrait])
                }
                pendingGridArt.removeFirst()
            }
        }
    }

    @MainActor
    @discardableResult
    func fetchMissingArt(for entry: Game, kinds: Set<ArtKind> = Set(ArtKind.allCases)) async -> Int {
        guard let game = games.first(where: { $0.id == entry.id }) else { return 0 }
        let missing = kinds.filter { !CoverFiles.has($0, for: game.id) }
        guard !missing.isEmpty else { return 0 }
        let art = await CoverArt.shared.fetchAll(originalName: game.originalName ?? game.title,
                                                title: game.title, system: game.system, kinds: missing)
        // A picker edit, removal or reclassification can happen while the requests are in flight.
        guard let current = games.first(where: { $0.id == game.id }),
              current.title == game.title, current.system == game.system,
              game.coverUpdatedAt == nil || current.coverUpdatedAt != nil else { return 0 }
        var additions = art.filter { !CoverFiles.has($0.key, for: game.id) }
        for (kind, data) in packageArt(for: game) where missing.contains(kind) && additions[kind] == nil
            && !CoverFiles.has(kind, for: game.id) {
            additions[kind] = data
        }
        for (kind, data) in additions { setArt(data, kind: kind, for: game.id) }
        return additions.count
    }

    /// Fetches artwork for games that are missing a kind. Returns how many games gained something.
    @MainActor
    func findMissingArt() async -> Int {
        var found = 0
        for game in games where !game.isDemo {
            if await fetchMissingArt(for: game) > 0 { found += 1 }
        }
        return found
    }

    func setSystem(_ system: GameSystem, for game: Game) {
        update(game) { $0.system = system }
    }

    private func update(_ game: Game, _ change: (inout Game) -> Void) {
        guard let index = games.firstIndex(where: { $0.id == game.id }) else { return }
        change(&games[index])
        save()
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: indexURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        games = (try? decoder.decode([Game].self, from: data)) ?? []
    }

    private func save() {
        try? writeIndex(games)
    }

    private func writeIndex(_ games: [Game]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(games).write(to: indexURL, options: .atomic)
    }

    /// Placeholder entries with invented titles, for screenshots and layout work. No game files are created.
    private func seedDemo() {
        let demo: [(String, GameSystem, Int64, Int?)] = [
            ("Skyline Drifters", .ps2, 3_420_000_000, 1),
            ("Moss and Ember", .gamecube, 1_360_000_000, 2),
            ("Orbit Courier", .wii, 4_100_000_000, 5),
            ("Paper Kingdoms", .gba, 16_000_000, 9),
            ("Glacier Run", .n64, 32_000_000, nil),
            ("Tiny Foundry", .nds, 128_000_000, nil),
            ("Lanternfall", .ps1, 610_000_000, 20),
            ("Comet Rally", .psp, 890_000_000, nil),
            ("Hollow Reef", .snes, 4_000_000, nil),
            ("Clockwork Derby", .wiiu, 9_800_000_000, nil),
            ("Signal Peak", .genesis, 2_000_000, nil),
            ("Brass Lagoon", .ps2, 2_750_000_000, nil),
            ("Pocket Cartographer", .gbc, 2_000_000, nil),
            ("Thistle Knights", .nes, 512_000, nil),
        ]
        games = demo.map { title, system, size, daysAgo in
            var game = Game(title: title, system: system, folder: "demo", fileName: "demo", sizeBytes: size)
            game.isDemo = true
            if let daysAgo {
                game.lastPlayedAt = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())
            }
            return game
        }
        games[0].isFavorite = true
        games[3].isFavorite = true
    }
}
