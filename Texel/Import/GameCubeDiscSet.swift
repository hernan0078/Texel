import Foundation

/// Dolphin changes discs from a playlist. Build one for unambiguous numbered
/// GameCube images selected in a batch, even if each disc came in its own archive.
enum GameCubeDiscSet {
    private struct Header: Hashable {
        let gameID: String
        let revision: UInt8
    }

    private struct Disc {
        let file: URL
        let header: Header
        let number: Int

        init?(_ url: URL) {
            guard let disc = GameCubeDiscHeader(url) else { return nil }
            file = url
            header = Header(gameID: disc.gameID, revision: disc.revision)
            number = disc.number
        }
    }

    private static func orderedSets(_ files: [URL]) -> [[Disc]] {
        Dictionary(grouping: files.compactMap(Disc.init), by: \.header).values.compactMap { group in
            guard group.count > 1 else { return nil }
            let discs = group.sorted { $0.number < $1.number }
            // Gaps or two copies of the same disc leave the files individually reviewable.
            return discs.enumerated().allSatisfy { $0.offset == $0.element.number } ? discs : nil
        }
    }

    struct Launch {
        let file: URL
        var discNumbers: [Int] = []
    }

    /// Boot the selected disc first, while giving Dolphin all siblings for manual and automatic swaps.
    /// Keep the selected library entry's game ID and saves regardless of which disc is in the drive.
    static func launch(for game: Game, in library: LibraryStore) -> Launch {
        let original = library.fileURL(for: game)
        let standalone = Launch(file: original)
        guard game.system == .gamecube else { return standalone }
        if original.pathExtension.lowercased() == "m3u" {
            guard let paths = try? DiscFiles.companions(of: original) else { return standalone }
            let discs = paths.compactMap(Disc.init)
            guard discs.count == paths.count, let first = discs.first,
                  discs.allSatisfy({ $0.header == first.header }),
                  Set(discs.map(\.number)) == Set(discs.indices) else { return standalone }
            return Launch(file: original, discNumbers: discs.map { $0.number + 1 })
        }
        guard Disc(original) != nil else { return standalone }
        let files = library.games.filter { $0.system == .gamecube }.map(library.fileURL(for:))
        guard let set = orderedSets(files).first(where: { $0.contains { $0.file == original } }),
              let start = set.firstIndex(where: { $0.file == original }),
              set.allSatisfy({ $0.file.path.rangeOfCharacter(from: .newlines) == nil }) else { return standalone }
        let ordered = set[start...] + set[..<start]
        let playlist = FileManager.default.temporaryDirectory.appendingPathComponent("GameCube-" + game.id.uuidString + ".m3u")
        do {
            try (ordered.map { $0.file.path }.joined(separator: "\n") + "\n").write(to: playlist, atomically: true, encoding: .utf8)
            return Launch(file: playlist, discNumbers: ordered.map { $0.number + 1 })
        } catch {
            return standalone
        }
    }

    static func combine(_ games: [StagedGame], in scratch: URL) -> [StagedGame] {
        let candidates = games.filter { $0.system == .gamecube && $0.extras.isEmpty }
        let byFile = Dictionary(grouping: candidates, by: \.primary)
        var replacements: [UUID: StagedGame] = [:]
        var consumed: Set<UUID> = []
        for set in orderedSets(candidates.map(\.primary)) {
            let ordered = set.compactMap { byFile[$0.file]?.first }
            guard let first = ordered.first, let combined = makePlaylist(ordered, in: scratch) else { continue }
            replacements[first.id] = combined
            consumed.formUnion(ordered.dropFirst().map(\.id))
        }
        return games.compactMap { consumed.contains($0.id) ? nil : replacements[$0.id] ?? $0 }
    }

    private static func makePlaylist(_ discs: [StagedGame], in scratch: URL) -> StagedGame? {
        let fm = FileManager.default
        let folder = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let first = discs[0]
        let stem = first.title.replacingOccurrences(of: #"(?i)[\s_.-]*(?:disc|disk)\s*0*1$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = stem.isEmpty ? first.title : stem
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            var files: [URL] = []
            for (index, disc) in discs.enumerated() {
                let name = "Disc \(index + 1)." + disc.primary.pathExtension.lowercased()
                let file = folder.appendingPathComponent(name)
                // Both locations belong to this import's staging area on the same volume.
                do { try fm.linkItem(at: disc.primary, to: file) }
                catch { try fm.copyItem(at: disc.primary, to: file) }
                files.append(file)
            }
            let playlist = folder.appendingPathComponent("Discs.m3u")
            let text = files.map(\.lastPathComponent).joined(separator: "\n") + "\n"
            try text.write(to: playlist, atomically: true, encoding: .utf8)
            return StagedGame(title: title, originalName: title, system: .gamecube, primary: playlist,
                              extras: files, sizeBytes: discs.reduce(Int64(text.utf8.count)) { $0 + $1.sizeBytes },
                              source: first.source, isDuplicate: false, include: true)
        } catch {
            try? fm.removeItem(at: folder)
            return nil
        }
    }
}
