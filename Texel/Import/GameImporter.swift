import Foundation
import Observation
import UIKit

/// A game that has been unpacked and identified but not yet added to the library.
/// A Switch DLC's own title ID and the game it belongs to.
struct SwitchAddOn: Equatable, Sendable {
    let id: UInt64
    let base: UInt64
}

struct StagedGame: Identifiable {
    enum CoverState { case searching, found, none }

    let id = UUID()
    var title: String
    /// The file's name without extension, kept for cover matching.
    let originalName: String
    var system: GameSystem
    let primary: URL
    let extras: [URL]
    /// For directory-based games, `primary` is the launch file inside the folder.
    var root: URL?
    let sizeBytes: Int64
    /// The archive or file the game came from.
    let source: String
    var isDuplicate: Bool
    var include: Bool
    /// The game's name in the libretro database when its checksum or disc serial was recognised.
    var databaseName: String?
    var separateDiscNumber: Int?
    var coverState: CoverState = .searching
    var coverData: Data?
    var cover: UIImage?
    /// A Switch update rather than a game: the title ID of the game it installs into. Added, it goes where the
    /// Switch core looks for updates instead of into the library.
    var switchUpdateFor: UInt64?
    /// Switch add-on content (DLC): the DLC's own title ID and the game it belongs to. Added, it goes into the Switch
    /// core's DLC list for that game instead of into the library.
    var switchAddOn: SwitchAddOn?
    /// A 3DS update or DLC (.cia) rather than a game: the title ID of the game it belongs to. Added, it is installed
    /// into the 3DS core's virtual SD card instead of going into the library.
    var n3dsPackageFor: UInt64?

    var sizeText: String { ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file) }

    func titleIncludingDisc(_ base: String) -> String {
        guard let separateDiscNumber else { return base }
        let stem = base.replacingOccurrences(of: #"(?i)[\s_.·-]*(?:disc|disk)\s*0*\d+$"#, with: "", options: .regularExpression)
        return stem.isEmpty ? String(format: "Disc %lld".localized, separateDiscNumber)
            : String(format: "%@ · Disc %lld".localized, stem, separateDiscNumber)
    }
}

/// One batch import: scan any number of files, archives and folders, review the result, then commit it.
@Observable
final class ImportSession {
    private(set) var staged: [StagedGame] = []
    private(set) var problems: [String] = []
    private(set) var scanningName: String?
    private(set) var passwordPrompt: String?
    @ObservationIgnored private var passwordReply: CheckedContinuation<String?, Never>?
    @ObservationIgnored private var cancelled = false

    @MainActor func answerPassword(_ value: String?) {
        passwordPrompt = nil
        let reply = passwordReply
        passwordReply = nil
        reply?.resume(returning: value)
    }

    @MainActor func cancelScan() {
        cancelled = true
        answerPassword(nil)
    }

    private(set) var isCommitting = false
    /// What the last commit couldn't install (3DS updates and DLC), for the caller to show.
    private(set) var commitProblems: [String] = []
    /// Things the player should know after a commit that worked, such as an update whose game isn't in the library.
    private(set) var commitNotes: [String] = []
    /// The source names (files or archives) of what the last commit added, so a caller can tidy them away.
    private(set) var committedSources: Set<String> = []

    @ObservationIgnored private let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("import-" + UUID().uuidString, isDirectory: true)

    var isScanning: Bool { scanningName != nil }
    var selectedCount: Int { staged.filter { $0.include && !$0.isDuplicate }.count }
    var duplicateCount: Int { staged.filter(\.isDuplicate).count }

    /// A file or disc ready to stage: a main file plus any track files it owns.
    private struct Unit {
        var primary: URL
        var extras: [URL] = []
        var problem: String?
        /// The game's folder when the game is a folder rather than a file.
        var root: URL?
        var name: String { (root ?? primary).lastPathComponent }
    }

    private struct Staged {
        var needsPassword = false
        var games: [StagedGame] = []
        var problems: [String] = []
    }

    // MARK: Editing the review list

    func setInclude(_ include: Bool, for id: StagedGame.ID) {
        guard let index = staged.firstIndex(where: { $0.id == id }) else { return }
        staged[index].include = include
    }

    func setTitle(_ title: String, for id: StagedGame.ID) {
        guard let index = staged.firstIndex(where: { $0.id == id }) else { return }
        staged[index].title = title
    }

    func setSystem(_ system: GameSystem, for id: StagedGame.ID) {
        guard let index = staged.firstIndex(where: { $0.id == id }) else { return }
        staged[index].system = system
        staged[index].coverState = .searching
        staged[index].cover = nil
        staged[index].coverData = nil
        findCover(for: id)
    }

    // MARK: Scan

    @MainActor
    func scan(_ urls: [URL], library: LibraryStore) async {
        guard scanningName == nil else { return }
        cancelled = false
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }

        scanningName = ""
        let units = await Task.detached { Self.expand(urls) }.value
        // A seed picked on its own (the game was added earlier) goes into seeddb.bin in expand(); say so.
        let seedsOnly = !urls.isEmpty && urls.allSatisfy {
            N3DSSeeds.singleSeedTitleID($0) != nil || $0.lastPathComponent.lowercased() == "seeddb.bin"
        }
        if units.isEmpty && seedsOnly {
            problems.append("Seed added. Open the 3DS game and press Play again.".localized)
        } else if units.isEmpty && !urls.isEmpty {
            problems.append("No game files or archives were found in what you picked.".localized)
        }

        var candidates: [StagedGame] = []
        for unit in units {
            if cancelled { break }
            scanningName = unit.name
            let folder = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
            var password = ""
            var result: Staged
            repeat {
                let attempt = password
                result = await Task.detached(priority: .userInitiated) { Self.stage(unit, into: folder, password: attempt) }.value
                if result.needsPassword {
                    try? FileManager.default.removeItem(at: folder)
                    if cancelled { break }
                    let reply: String? = await withCheckedContinuation { continuation in
                        passwordReply = continuation
                        passwordPrompt = attempt.isEmpty ? unit.name : String(format: "Try another password for %@".localized, unit.name)
                    }
                    guard let reply else { break }
                    password = reply
                }
            } while result.needsPassword
            if cancelled {
                try? FileManager.default.removeItem(at: folder)
                break
            }
            problems.append(contentsOf: result.problems)
            candidates.append(contentsOf: result.games)
        }
        let batch = candidates
        let root = scratch
        let games = await Task.detached { GameCubeDiscSet.combine(batch, in: root) }.value
        for var game in games {
            let disc = game.system == .gamecube ? GameCubeDiscHeader(game.primary) : nil
            let baseTitle = game.title
            if let disc, disc.number > 0 || game.originalName.range(of: #"(?i)\b(?:disc|disk)[\s_-]*\d+\b"#, options: .regularExpression) != nil {
                game.separateDiscNumber = disc.number + 1
                game.title = game.titleIncludingDisc(baseTitle)
            }
            func matches(_ title: String, _ system: GameSystem, _ size: Int64, _ file: @autoclosure () -> URL) -> Bool {
                guard system == game.system, size == game.sizeBytes, title == game.title || title == baseTitle else { return false }
                if let disc, let existing = GameCubeDiscHeader(file()) {
                    return disc.gameID == existing.gameID && disc.revision == existing.revision && disc.number == existing.number
                }
                return true
            }
            let known = library.games.contains { matches($0.title, $0.system, $0.sizeBytes, library.fileURL(for: $0)) }
                || staged.contains { matches($0.title, $0.system, $0.sizeBytes, $0.primary) }
            game.isDuplicate = known
            game.include = !known
            staged.append(game)
            if !known && game.switchUpdateFor == nil && game.switchAddOn == nil { findCover(for: game.id) } else { setCoverState(.none, for: game.id) }
        }
        scanningName = nil
    }

    /// Flattens folders into files, keeps game folders whole and lets each .cue claim the track files it names.
    private static func expand(_ urls: [URL]) -> [Unit] {
        let fm = FileManager.default
        var files: [URL] = []
        var folders: [Unit] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                collect(in: url, files: &files, folders: &folders)
            } else if url.lastPathComponent.lowercased() == "eboot.bin",
                      VitaContent.inFolder(url.deletingLastPathComponent()) != nil {
                folders.append(Unit(primary: url, root: url.deletingLastPathComponent()))
            } else {
                files.append(url)
            }
        }
        // 3DS seeds that come with a game ("00040000001BEF00.dat" next to an eShop .cia, or a seeddb.bin) go into
        // Texel's seeddb.bin, where decryption looks for them; they aren't games.
        files.removeAll { url in
            guard N3DSSeeds.singleSeedTitleID(url) != nil || url.lastPathComponent.lowercased() == "seeddb.bin" else { return false }
            _ = try? N3DSSeeds.add(from: url, to: SystemFile.n3dsSeedsFile)
            return true
        }
        // A lone .ncz is one part of a compressed Switch game, not a game; say so instead of skipping it silently.
        let parts = files.filter { $0.pathExtension.lowercased() == SwitchCompressed.partExtension }
            .map { Unit(primary: $0, problem: compressedSwitchPartMessage($0.lastPathComponent)) }
        return folders + parts + group(files).filter {
            RomIdentifier.isRom($0.primary) || SwitchCompressed.isContainer($0.primary) || ArchiveKind.detect($0.primary) != nil
        }
    }

    static func compressedSwitchPartMessage(_ source: String) -> String {
        String(format: "%@: an .ncz file is only one part of a compressed Switch game. Import the whole game as .nsz or .xcz.".localized, source)
    }

    /// Why an archive gave no games, naming what it held.
    static func nothingPlayable(in files: [URL], source: String) -> String {
        let extensions = files.map { $0.pathExtension.lowercased() }
        if extensions.contains(SwitchCompressed.partExtension) { return compressedSwitchPartMessage(source) }
        if files.isEmpty { return String(format: "%@: the archive has no files in it.".localized, source) }
        if extensions.contains(where: ArchiveExtractor.nestedExtensions.contains) {
            return String(format: "%@: the games are inside archives nested too deeply. Unpack it on a computer, then import the games.".localized, source)
        }
        let kinds = Set(extensions.filter { !$0.isEmpty }).sorted().prefix(4).map { "." + $0 }
        if kinds.isEmpty { return String(format: "%@: no supported game files inside.".localized, source) }
        return String(format: "%@: no supported game files inside (it holds %@ files).".localized, source, kinds.joined(separator: ", "))
    }

    /// Walks a folder. A folder that is itself a game is kept as one unit and not looked into.
    private static func collect(in folder: URL, files: inout [URL], folders: inout [Unit]) {
        if let launch = RomIdentifier.launchFile(inGameFolder: folder) {
            folders.append(Unit(primary: launch, root: folder))
            return
        }
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent("sce_sys/param.sfo").path) {
            // Keep metadata, license and track-sized .bin files from becoming separate games.
            folders.append(Unit(primary: folder, problem: String(format: "%@: expected a Vita base game with readable metadata and eboot.bin.".localized, folder.lastPathComponent)))
            return
        }
        let items = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        for item in items where !item.path.contains("__MACOSX") {
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                collect(in: item, files: &files, folders: &folders)
            } else {
                files.append(item)
            }
        }
    }

    /// Room kept free after an import so iOS and the game's own saves still have space.
    private static let spaceMargin: Int64 = 300 * 1024 * 1024

    /// Space iOS will make available for files the player chose to keep (it may clear caches to find it).
    private static func freeSpace(at url: URL) -> Int64? {
        #if DEBUG
        // Test hook: `-importFreeSpace <bytes>` pretends the device has only this much room.
        if let override = UserDefaults.standard.object(forKey: "importFreeSpace") as? Int64 { return override }
        #endif
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { return true }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) { return true }
        return (ns.userInfo[NSUnderlyingErrorKey] as? Error).map(isOutOfSpace) ?? false
    }

    private static func notEnoughSpace(_ source: String, needed: Int64, free: Int64) -> String {
        let format = { ByteCountFormatter.string(fromByteCount: max($0, 0), countStyle: .file) }
        return String(format: "%@: not enough space on this %@. It needs about %@ and %@ is free. Delete some apps, videos or games, then add it again.".localized,
                      source, UIDevice.current.model, format(needed + spaceMargin), format(free))
    }

    private static func folderSize(_ folder: URL, system: GameSystem) -> Int64 {
        var total: Int64 = 0
        // Finder metadata may be present in a Vita dump and absent in a VPK of the same game.
        let options: FileManager.DirectoryEnumerationOptions = system == .vita ? [.skipsHiddenFiles] : []
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey], options: options)
        while let item = walker?.nextObject() as? URL {
            total += Int64((try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    private static func group(_ files: [URL]) -> [Unit] {
        var claimed = Set<URL>()
        var units: [Unit] = []
        // Resolve playlists first so their cue sheets and tracks become one library game.
        for ext in ["m3u", "gdi", "cue"] {
            for file in files where file.pathExtension.lowercased() == ext && !claimed.contains(file.standardizedFileURL) {
                do {
                    let companions = try DiscFiles.companions(of: file)
                    units.append(Unit(primary: file, extras: companions))
                    claimed.formUnion(companions)
                } catch {
                    units.append(Unit(primary: file, problem: error.localizedDescription))
                }
                claimed.insert(file.standardizedFileURL)
            }
        }
        for file in files where !claimed.contains(file.standardizedFileURL) {
            units.append(Unit(primary: file))
        }
        return units
    }

    /// Unpacks an archive, or copies a loose game, into the session's scratch folder and identifies what is there.
    private static func stage(_ unit: Unit, into folder: URL, password: String) -> Staged {
        let fm = FileManager.default
        var result = Staged()
        let source = unit.name
        var found: [Unit] = []

        if unit.primary.pathExtension.lowercased() == "pkg", VitaContent.inPackage(unit.primary) == nil {
            result.problems.append(String(format: "%@: this file is not a supported PlayStation Vita base game package.".localized, source))
            return result
        }
        if let problem = unit.problem {
            result.problems.append(problem)
            return result
        }
        // Check space before copying a large game: a full disk partway through a multi-gigabyte copy is slow to fail
        // and leaves the player guessing. Archives can unpack larger than they are, so they get twice their size.
        let sourceSize = unit.root.map { folderSize($0, system: .vita) }
            ?? ([unit.primary] + unit.extras).reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        // A compressed Switch game isn't copied: it is converted straight into the scratch folder, to its own size.
        let compressedSwitch = unit.root == nil && SwitchCompressed.isContainer(unit.primary)
        let needed = compressedSwitch ? ((try? SwitchCompressed.convertedSize(of: unit.primary)) ?? sourceSize * 2)
            : (unit.root == nil && !RomIdentifier.isRom(unit.primary) && ArchiveKind.detect(unit.primary) != nil) ? sourceSize * 2 : sourceSize
        if let free = freeSpace(at: folder.deletingLastPathComponent()), needed + spaceMargin > free {
            result.problems.append(notEnoughSpace(source, needed: needed, free: free))
            return result
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if let root = unit.root {
                // A game folder is copied whole; the file to open keeps its place inside it.
                let copy = folder.appendingPathComponent(root.lastPathComponent, isDirectory: true)
                try fm.copyItem(at: root, to: copy)
                let relative = unit.primary.pathComponents.dropFirst(root.pathComponents.count)
                found = [Unit(primary: relative.reduce(copy) { $0.appendingPathComponent($1) }, root: copy)]
            } else if compressedSwitch {
                found = [unit]
            } else if !RomIdentifier.isRom(unit.primary), let kind = ArchiveKind.detect(unit.primary) {
                try ArchiveExtractor.extract(unit.primary, kind: kind, to: folder, password: password)
                // Archives inside the archive (a ZIP of ZIPs) are opened too.
                let nested = try ArchiveExtractor.extractNested(in: folder, password: password)
                result.problems += nested.problems.map { source + " · " + $0 }
                var files: [URL] = []
                var folders: [Unit] = []
                collect(in: folder, files: &files, folders: &folders)
                if unit.primary.pathExtension.lowercased() == "vpk" {
                    found = folders.filter { $0.problem != nil || $0.primary.lastPathComponent == "eboot.bin" }
                } else {
                    found = folders + group(files).filter { RomIdentifier.isRom($0.primary) || SwitchCompressed.isContainer($0.primary) }
                }
                if found.isEmpty { result.problems.append(nothingPlayable(in: files, source: source)) }
            } else {
                var copied = Unit(primary: folder.appendingPathComponent(unit.primary.lastPathComponent))
                try fm.copyItem(at: unit.primary, to: copied.primary)
                for extra in unit.extras {
                    copied.extras.append(try DiscFiles.copy(extra, beside: unit.primary, into: folder))
                }
                found = [copied]
            }
        } catch ArchiveError.passwordRequired {
            result.needsPassword = true
            return result
        } catch {
            try? fm.removeItem(at: folder)
            if isOutOfSpace(error) {
                result.problems.append(notEnoughSpace(source, needed: needed, free: freeSpace(at: folder.deletingLastPathComponent()) ?? 0))
            } else {
                result.problems.append("\(source): \(error.localizedDescription)")
            }
            return result
        }

        for var item in found {
            if let problem = item.problem { result.problems.append(problem); continue }
            if item.root == nil, SwitchCompressed.isContainer(item.primary) {
                let converted = decompressSwitchGame(item.primary, into: folder, source: source)
                guard let url = converted.url else {
                    result.problems += converted.problem.map { [$0] } ?? []
                    continue
                }
                item.primary = url
            }
            do {
                for descriptor in [item.primary] + item.extras where descriptor.pathExtension.lowercased() == "cue" {
                    try DiscFiles.repairStagedCue(descriptor, under: folder)
                }
            } catch {
                result.problems.append(source + " · " + error.localizedDescription)
                continue
            }
            guard let system = RomIdentifier.system(for: item.primary) else { continue }
            let size = item.root.map { folderSize($0, system: system) } ?? ([item.primary] + item.extras).reduce(Int64(0)) { total, file in
                total + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            let vita = system == .vita ? (item.root.flatMap(VitaContent.inFolder) ?? VitaContent.inPackage(item.primary)) : nil
            var updateFor: UInt64?
            var addOn: SwitchAddOn?
            if system == .nintendoSwitch, let kind = SwitchPackage.kind(of: item.primary) {
                switch kind {
                case .game: break
                case .update(let base): updateFor = base
                case .addOn(let base):
                    if let id = SwitchPackage.titleID(of: item.primary) { addOn = SwitchAddOn(id: id, base: base) }
                }
            }
            var packageFor: UInt64?
            var title = vita?.title ?? item.root.map(RomIdentifier.cleanTitle(fromFolder:)) ?? RomIdentifier.cleanTitle(from: item.primary)
            if system == .nintendoSwitch, item.root == nil, SwitchPackage.isComplete(item.primary) == false {
                result.problems.append(String(format: "%@ is incomplete or damaged: it's shorter than its own header says. Copy it again, or dump it again.".localized, source))
                continue
            }
            if system == .n3ds, item.root == nil, N3DSPackage.isComplete(item.primary) == false {
                result.problems.append(String(format: "%@ is incomplete or damaged: it's shorter than its own header says. Copy it again, or dump it again.".localized, source))
                continue
            }
            if system == .n3ds, item.root == nil, let kind = N3DSPackage.kind(of: item.primary) {
                switch kind {
                case .game: break
                case .unusable:
                    result.problems.append(String(format: "%@ is a 3DS system title or theme, which Texel can't play or install.".localized, source))
                    continue
                case .update(let base):
                    packageFor = base
                    title = String(format: "%@ · Update".localized, title)
                case .addOn(let base):
                    packageFor = base
                    title = String(format: "%@ · DLC".localized, title)
                }
            }
            if updateFor != nil { title = String(format: "%@ · Update".localized, title) }
            if addOn != nil { title = String(format: "%@ · DLC".localized, title) }
            result.games.append(StagedGame(
                title: title,
                originalName: vita?.title ?? item.root?.lastPathComponent ?? item.primary.deletingPathExtension().lastPathComponent,
                system: system, primary: item.primary, extras: item.extras, root: item.root, sizeBytes: size,
                source: source, isDuplicate: false, include: true, switchUpdateFor: updateFor, switchAddOn: addOn, n3dsPackageFor: packageFor))
        }
        return result
    }

    /// Turns an .nsz or .xcz into the .nsp or .xci the Switch engine opens, in its own folder inside `folder`.
    /// A copy that was unpacked from an archive is deleted afterwards; a file the player picked is left alone.
    private static func decompressSwitchGame(_ file: URL, into folder: URL, source: String) -> (url: URL?, problem: String?) {
        let fm = FileManager.default
        let name = file.lastPathComponent == source ? source : source + " · " + file.lastPathComponent
        let output = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = output.appendingPathComponent(SwitchCompressed.convertedName(for: file))
        var size: Int64 = 0
        do {
            size = try SwitchCompressed.convertedSize(of: file)
            if let free = freeSpace(at: folder), size + spaceMargin > free {
                return (nil, notEnoughSpace(name, needed: size, free: free))
            }
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            try SwitchCompressed.convert(file, to: destination)
        } catch {
            try? fm.removeItem(at: output)
            guard let failure = error as? SwitchCompressed.Failure else {
                return (nil, isOutOfSpace(error) ? notEnoughSpace(name, needed: size, free: freeSpace(at: folder) ?? 0)
                    : "\(name): \(error.localizedDescription)")
            }
            switch failure.kind {
            case .damaged:
                return (nil, String(format: "%@: this compressed Switch game is damaged or incomplete, so Texel can't convert it. Copy it again, or compress it again with nsz.".localized, name))
            case .unsupported:
                return (nil, String(format: "%@: this compressed Switch game uses a format Texel can't convert yet. Decompress it to .nsp or .xci on a computer, then import that.".localized, name))
            case .noSpace:
                return (nil, notEnoughSpace(name, needed: size, free: freeSpace(at: folder) ?? 0))
            case .cancelled, .other:
                return (nil, String(format: "%@: the compressed Switch game couldn't be converted (%@).".localized, name, failure.detail))
            }
        }
        if file.resolvingSymlinksInPath().path.hasPrefix(folder.resolvingSymlinksInPath().path + "/") { try? fm.removeItem(at: file) }
        return (destination, nil)
    }

    // MARK: Covers

    private func setCoverState(_ state: StagedGame.CoverState, for id: StagedGame.ID) {
        guard let index = staged.firstIndex(where: { $0.id == id }) else { return }
        staged[index].coverState = state
    }

    /// Identifies the game from its contents where possible, then looks for its cover.
    private func findCover(for id: StagedGame.ID) {
        guard let game = staged.first(where: { $0.id == id }) else { return }
        Task { @MainActor in
            var title = game.title
            var lookupName = game.originalName
            let recognised = await GameIdentifier.shared.identify(primary: game.primary, extras: game.extras, system: game.system)
            if let recognised, let index = staged.firstIndex(where: { $0.id == id }), staged[index].system == game.system {
                staged[index].databaseName = recognised
                lookupName = recognised
                // The database's title replaces the file-name guess unless the user already typed their own.
                if staged[index].title == game.title {
                    title = GameIdentifier.displayTitle(fromDatabaseName: recognised)
                    staged[index].title = game.titleIncludingDisc(title)
                }
            }

            let match = await CoverArt.shared.find(originalName: lookupName, title: title, system: game.system)
            guard let index = staged.firstIndex(where: { $0.id == id }), staged[index].system == game.system else { return }
            staged[index].coverData = match?.data
            if recognised == nil, let match, staged[index].title == game.title {
                // No content match, but a name match still gives the proper spelling.
                let canonical = game.titleIncludingDisc(GameIdentifier.displayTitle(fromDatabaseName: match.name))
                if CoverArt.key(canonical) == CoverArt.key(game.title) { staged[index].title = canonical }
            }
            staged[index].cover = match.flatMap { UIImage(data: $0.data) }
            staged[index].coverState = match == nil ? .none : .found
        }
    }

    // MARK: Commit

    /// Moves every selected game into the library. Returns how many were added.
    @MainActor
    func commit(into library: LibraryStore) async -> Int {
        isCommitting = true
        defer { isCommitting = false }
        let chosen = staged.filter { $0.include && !$0.isDuplicate }
        let gamesDirectory = library.gamesDirectory

        // Switch updates and DLC whose game is neither in the library nor among the games being added now.
        let switchGameFiles = library.games.filter { $0.system == .nintendoSwitch }.map { library.fileURL(for: $0) }
            + chosen.filter { $0.system == .nintendoSwitch && $0.switchUpdateFor == nil && $0.switchAddOn == nil }.map(\.primary)
        let withoutGame = chosen.filter { item in
            guard let base = item.switchUpdateFor ?? item.switchAddOn?.base else { return false }
            return SwitchPackage.libraryHasGame(base, switchGameFiles: switchGameFiles) == false
        }.map { (title: $0.title, source: $0.source) }

        let updates = chosen.filter { $0.switchUpdateFor != nil }
        let installed = await Task.detached(priority: .userInitiated) { () -> [String] in
            updates.compactMap { item in
                guard let base = item.switchUpdateFor else { return nil }
                return (try? SwitchPackage.installUpdate(item.primary, base: base)) == nil ? nil : item.source
            }
        }.value
        // Switch DLC goes into the core's DLC list for its game.
        let addOns = chosen.filter { $0.switchAddOn != nil }
        let addOnResults = await Task.detached(priority: .userInitiated) { () -> [(String, String?)] in
            addOns.map { item in
                guard let addOn = item.switchAddOn else { return (item.source, nil) }
                do {
                    try SwitchPackage.installAddOn(item.primary, titleID: addOn.id, base: addOn.base)
                    return (item.source, nil)
                } catch {
                    return (item.source, "\(item.title): \(error.localizedDescription)")
                }
            }
        }.value
        // 3DS updates and DLC go into the 3DS core's virtual SD card (decrypted first when needed).
        let packages = chosen.filter { $0.n3dsPackageFor != nil }
        let packageResults = await Task.detached(priority: .userInitiated) { () -> [(String, String?)] in
            packages.map { item in
                do {
                    try N3DSPackage.install(item.primary)
                    return (item.source, nil)
                } catch {
                    return (item.source, "\(item.title): \(error.localizedDescription)")
                }
            }
        }.value
        let installedPackages = packageResults.filter { $0.1 == nil }.map(\.0) + addOnResults.filter { $0.1 == nil }.map(\.0)
        commitProblems = (addOnResults + packageResults).compactMap(\.1)
        let installedNow = Set(installed + installedPackages)
        commitNotes = withoutGame.filter { installedNow.contains($0.source) }.map {
            String(format: "%@ is installed, but its game isn’t in your library yet. Add the game and it will use it.".localized, $0.title)
        }
        let games = chosen.filter { $0.switchUpdateFor == nil && $0.switchAddOn == nil && $0.n3dsPackageFor == nil }
        let moved = await Task.detached(priority: .userInitiated) { () -> [(Game, Data?, String)] in
            let fm = FileManager.default
            var done: [(Game, Data?, String)] = []
            for item in games {
                let folderName = UUID().uuidString
                let folder = gamesDirectory.appendingPathComponent(folderName, isDirectory: true)
                do {
                    var fileName = item.primary.lastPathComponent
                    if let root = item.root {
                        // The game folder becomes the library folder; the file to open may sit deeper inside it.
                        try fm.createDirectory(at: gamesDirectory, withIntermediateDirectories: true)
                        try fm.moveItem(at: root, to: folder)
                        fileName = item.primary.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                    } else {
                        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                        for file in item.extras {
                            _ = try DiscFiles.copy(file, beside: item.primary, into: folder)
                        }
                        try fm.moveItem(at: item.primary, to: folder.appendingPathComponent(fileName))
                    }
                    var game = Game(
                        title: item.title.isEmpty ? item.originalName : item.title, system: item.system,
                        folder: folderName, fileName: fileName, sizeBytes: item.sizeBytes)
                    game.originalName = item.databaseName ?? item.originalName
                    done.append((game, item.coverData, item.source))
                } catch {
                    try? fm.removeItem(at: folder)
                }
            }
            return done
        }.value

        library.add(moved.map(\.0))
        committedSources = Set(moved.map(\.2) + installed + installedPackages)
        for (game, cover, _) in moved {
            if let cover { library.setArt(cover, kind: .box, for: game.id) }
            // Wide, portrait and banner art arrive in the background after the game is in the library.
            Task { await library.fetchMissingArt(for: game) }
        }
        discard()
        return moved.count + installed.count + installedPackages.count
    }

    /// Clears the review list and deletes everything that was unpacked.
    func discard() {
        staged = []
        problems = []
        try? FileManager.default.removeItem(at: scratch)
    }
}
