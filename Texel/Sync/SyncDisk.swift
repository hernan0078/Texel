import Foundation

struct SyncJournal: Codable {
    var generations: [UUID: UInt64] = [:]
    var miiGenerations: [UUID: UInt64]?
    var extdataGenerations: [UUID: UInt64]?
    var installed: [String: UUID] = [:]
    var seen: [String: [String: SaveRevision]] = [:]
    var fingerprints: [String: Fingerprint] = [:]

    struct Fingerprint: Codable {
        let date: Date
        let inode: UInt64
        let blob: SyncBlob
        var attributeDate: Date?
    }
}

struct SyncFiles {
    var blobs: [String: SyncBlob] = [:]
    var urls: [String: URL] = [:]
    var date = Date.distantPast
}

final class SyncDisk {
    let support: URL
    let games: URL
    let stateFile: URL
    var journal: SyncJournal
    private let fm = FileManager.default
    private var inspected = Set<String>()

    init(support: URL, games: URL, writer: UUID) throws {
        self.support = support
        self.games = games
        var folder = support.appendingPathComponent("CloudSync", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        stateFile = folder.appendingPathComponent(writer.uuidString + ".json")
        journal = fm.fileExists(atPath: stateFile.path)
            ? try JSONDecoder().decode(SyncJournal.self, from: Data(contentsOf: stateFile)) : SyncJournal()
    }

    func saveJournal() throws { try JSONEncoder().encode(journal).write(to: stateFile, options: .atomic) }

    func finishScan() { journal.fingerprints = journal.fingerprints.filter { inspected.contains($0.key) } }

    private func include(_ url: URL, as name: String, into files: inout SyncFiles) throws {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .attributeModificationDateKey]
        let props = try url.resourceValues(forKeys: keys)
        guard props.isRegularFile == true, props.isSymbolicLink != true, let date = props.contentModificationDate,
              let size = props.fileSize else { throw SyncProblem(String(format: "Cannot sync the file “%@”.".localized, url.lastPathComponent)) }
        // App containers may move between launches. Cache only against a local relative path.
        let key = url.path.hasPrefix(games.path + "/") ? "G/" + url.path.dropFirst(games.path.count + 1)
            : "S/" + url.path.dropFirst(support.path.count + 1)
        inspected.insert(key)
        let inode = (try fm.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let blob: SyncBlob
        // In-place imports can preserve the file's size and modification time. Its metadata change date still advances.
        if let changed = props.attributeModificationDate, let cached = journal.fingerprints[key],
           cached.attributeDate == changed, cached.date == date, cached.inode == inode, cached.blob.size == Int64(size) {
            blob = cached.blob
        } else {
            blob = try SyncBlob.read(url)
            let after = try fm.attributesOfItem(atPath: url.path)
            let current = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.attributeModificationDateKey])
            guard blob.size == Int64(size), after[.modificationDate] as? Date == date,
                  current.attributeModificationDate == props.attributeModificationDate,
                  (after[.systemFileNumber] as? NSNumber)?.uint64Value == inode else {
                throw SyncProblem("A local file changed during sync. Try again.")
            }
            journal.fingerprints[key] = .init(date: date, inode: inode, blob: blob, attributeDate: props.attributeModificationDate)
        }
        files.blobs[name] = blob
        files.urls[name] = url
        files.date = max(files.date, date)
    }

    func tree(_ folder: URL, extdata: Bool = false) throws -> SyncFiles {
        var files = SyncFiles()
        func walk(_ directory: URL, prefix: String) throws {
            try Task.checkCancellation()
            let props = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard props.isDirectory == true, props.isSymbolicLink != true else { throw SyncProblem("A sync folder is unavailable.") }
            for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey], options: [.skipsHiddenFiles]) {
                if extdata && prefix.isEmpty && !["user", "boss", "metadata", "icon"].contains(url.lastPathComponent) { continue }
                let name = prefix + url.lastPathComponent
                guard SyncedGame.safePath(name) else { throw SyncProblem(String(format: "The filename “%@” cannot be synced.".localized, name)) }
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true { throw SyncProblem("A game folder contains a symbolic link.") }
                if values.isDirectory == true { try walk(url, prefix: name + "/") }
                else { try include(url, as: name, into: &files) }
            }
        }
        try walk(folder, prefix: "")
        return files
    }

    func rom(_ game: Game) throws -> (SyncedGame, SyncFiles) {
        guard SyncedGame.safePath(game.folder), !game.folder.contains("/") else { throw SyncProblem("Invalid local game folder.") }
        let files = try tree(games.appendingPathComponent(game.folder, isDirectory: true))
        let entry = SyncedGame(title: game.title, system: game.system.rawValue, launch: game.fileName, files: files.blobs)
        try entry.validate(key: entry.key)
        return (entry, files)
    }

    private func stateDirectory(_ id: UUID) -> URL { support.appendingPathComponent("States/" + id.uuidString) }
    private func batteryURL(_ id: UUID) -> URL { support.appendingPathComponent("Saves/" + id.uuidString + ".sav") }

    func slots(for id: UUID) throws -> [String: SyncFiles] {
        var slots = try fileSlots(ConsoleSave.gameRules(for: id))
        let battery = batteryURL(id)
        if fm.fileExists(atPath: battery.path) { try include(battery, as: "sav", into: &slots["battery", default: SyncFiles()]) }
        let folder = stateDirectory(id)
        if fm.fileExists(atPath: folder.path) {
            for state in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where state.pathExtension == "state" {
                let name = state.deletingPathExtension().lastPathComponent
                guard SyncSlot.isState(name) else { continue }
                var files = SyncFiles()
                try include(state, as: "state", into: &files)
                let stateDate = files.date
                let thumb = state.deletingPathExtension().appendingPathExtension("png")
                if fm.fileExists(atPath: thumb.path) { try include(thumb, as: "png", into: &files) }
                files.date = stateDate
                slots[name] = files
            }
        }
        return slots
    }

    func consoleSlots() throws -> [String: SyncFiles] { try fileSlots(ConsoleSave.rules) }

    private func fileSlots(_ rules: [ConsoleSave]) throws -> [String: SyncFiles] {
        var slots: [String: SyncFiles] = [:]
        for rule in rules {
            try rule.enumerate(in: support) { slot, url in
                if rule.singleFile { try include(url, as: "save", into: &slots[slot, default: SyncFiles()]) }
                else { slots[slot] = try tree(url, extdata: SyncSlot.is3DSExtdata(slot)) }
            }
        }
        return slots
    }

    /// Download and verify first. Only the local commit runs on the main actor beside game launch.
    func installSlot(_ slot: String, gameID: UUID?, revision: SaveRevision, staged: URL) throws {
        let rules = gameID.map { ConsoleSave.gameRules(for: $0) } ?? ConsoleSave.rules
        if let (rule, relative) = ConsoleSave.location(slot, in: rules) {
            let target = support.appendingPathComponent(rule.root).appendingPathComponent(relative)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if SyncSlot.is3DSExtdata(slot) {
                // Preserve anything the game did not put in one of the archive's four native entries.
                // The pinned FS service requires both directories to open empty, formatted archives.
                if !revision.files.isEmpty {
                    for name in ["user", "boss"] {
                        try fm.createDirectory(at: staged.appendingPathComponent(name), withIntermediateDirectories: true)
                    }
                }
                if fm.fileExists(atPath: target.path) {
                    for child in try fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
                    where !["user", "boss", "metadata", "icon"].contains(child.lastPathComponent) {
                        try fm.copyItem(at: child, to: staged.appendingPathComponent(child.lastPathComponent))
                    }
                }
                if try fm.contentsOfDirectory(atPath: staged.path).isEmpty {
                    if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                } else { try replace(target, with: staged) }
                return
            }
            if revision.files.isEmpty {
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            } else { try replace(target, with: rule.singleFile ? staged.appendingPathComponent("save") : staged) }
            return
        }
        guard let gameID else { throw SyncProblem("The game for this save is unavailable.") }
        let destinations: [(String, URL)]
        if slot == "battery" { destinations = [("sav", batteryURL(gameID))] }
        else {
            let base = stateDirectory(gameID).appendingPathComponent(slot)
            destinations = [("state", base.appendingPathExtension("state")), ("png", base.appendingPathExtension("png"))]
        }
        // Keep the previous state and its picture together if the second file operation fails.
        var undo: [(URL, URL?)] = []
        do {
            for (name, destination) in destinations {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                var backup: URL?
                if fm.fileExists(atPath: destination.path) {
                    backup = staged.appendingPathComponent(".previous-" + name)
                    try fm.copyItem(at: destination, to: backup!)
                }
                undo.append((destination, backup))
                if revision.files[name] != nil {
                    let file = staged.appendingPathComponent(name)
                    try fm.setAttributes([.modificationDate: revision.date], ofItemAtPath: file.path)
                    try replace(destination, with: file)
                } else if backup != nil { try fm.removeItem(at: destination) }
            }
        } catch {
            for (destination, backup) in undo.reversed() {
                if let backup { try replace(destination, with: backup) }
                else if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            }
            throw error
        }
    }

    private func replace(_ url: URL, with staged: URL) throws {
        if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: staged, options: .usingNewMetadataOnly) }
        else { try fm.moveItem(at: staged, to: url) }
    }
}
