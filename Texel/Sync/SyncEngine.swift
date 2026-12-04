import Foundation

/// One pass, owned by a single task. Other devices always write different catalogs, so offline
/// edits can arrive in either order without replacing another player's account of what changed.
final class SyncEngine {
    private let storage: SyncStorage
    private let disk: SyncDisk
    private let writer: UUID
    private let deviceName: String
    private let fm = FileManager.default
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("texel-sync-" + UUID().uuidString)
    private var objects: [String: CloudObject] = [:]
    private var catalogs: [UUID: SyncCatalog] = [:]
    private var extdataCatalogs: [UUID: SyncCatalog] = [:]
    private var sidecars: [UUID: SyncCatalog] = [:]
    private var ownInlineMiis: SaveRevision?
    private var own: SyncCatalog

    init(storage: SyncStorage, disk: SyncDisk, writer: UUID, deviceName: String) {
        self.storage = storage
        self.disk = disk
        self.writer = writer
        self.deviceName = deviceName
        own = SyncCatalog(writer: writer)
    }

    private func temp() -> URL { scratch.appendingPathComponent(UUID().uuidString) }
    private enum SaveSpace: String {
        case ordinary = "save-", miis = "wii-miis-save-", extdata = "3ds-extdata-save-"
        init(slot: String) {
            if slot == SyncSlot.wiiMiis { self = .miis }
            else if SyncSlot.is3DSExtdata(slot) { self = .extdata }
            else { self = .ordinary }
        }
    }
    private func blobName(_ blob: SyncBlob, owner: UUID?, space: SaveSpace = .ordinary) -> String {
        let prefix = space.rawValue
        return owner.map { prefix + "\($0.uuidString)-\(blob.hash)" } ?? "rom-\(blob.hash)"
    }

    private func missing(_ blob: SyncBlob, owner: UUID?, space: SaveSpace = .ordinary) -> Bool {
        let parts = SyncParts(name: blobName(blob, owner: owner, space: space), blob: blob)
        return (0..<parts.count).contains { objects[parts.name($0)] == nil }
    }

    private var partials: URL { disk.stateFile.deletingLastPathComponent().appendingPathComponent("Transfers-" + writer.uuidString) }

    private func readCatalogs() async throws {
        for object in try await storage.list() {
            try Task.checkCancellation()
            // Names from a provider are untrusted. Only generated names become paths or catalog IDs.
            if object.name.hasSuffix(".json") {
                let prefix = ["device-", "wii-miis-", "3ds-extdata-"].first { object.name.hasPrefix($0) }
                guard let prefix else { continue }
                if object.name.hasPrefix(prefix),
                   let id = UUID(uuidString: String(object.name.dropFirst(prefix.count).dropLast(5))),
                   object.name == prefix + id.uuidString + ".json" {
                    let file = temp()
                    try await storage.download(object, to: file)
                    let catalog = try JSONDecoder().decode(SyncCatalog.self, from: Data(contentsOf: file))
                    try catalog.validate(named: object.name)
                    // A retried Drive creation can leave duplicate names. Keep the matching object
                    // handle for the latest generation when replacing either type of catalog.
                    switch prefix {
                    case "3ds-extdata-":
                        guard try catalog.isNewer(than: extdataCatalogs[id]) else { continue }
                        extdataCatalogs[id] = catalog
                    case "wii-miis-":
                        guard try catalog.isNewer(than: sidecars[id]) else { continue }
                        sidecars[id] = catalog
                    default:
                        guard try catalog.isNewer(than: catalogs[id]) else { continue }
                        catalogs[id] = catalog
                    }
                }
            }
            objects[object.name] = object
        }
        for (id, generation) in disk.journal.generations where (catalogs[id]?.generation ?? 0) < generation {
            throw SyncProblem("The cloud provider is still catching up with a previous sync. Try again shortly.")
        }
        for (id, catalog) in catalogs { disk.journal.generations[id] = catalog.generation }
        for (id, generation) in disk.journal.miiGenerations ?? [:] where (sidecars[id]?.generation ?? 0) < generation {
            throw SyncProblem("The cloud provider is still catching up with Wii Mii changes. Try again shortly.")
        }
        ownInlineMiis = catalogs[writer]?.miis
        for (id, sidecar) in sidecars {
            // Early versions stored the revision in the main catalog. A newer revision from
            // either representation wins, including a deletion with an empty file map.
            let inline = catalogs[id]?.miis.map { SyncCatalog(miis: $0) }
            if try sidecar.isNewer(than: inline) {
                catalogs[id, default: SyncCatalog(writer: id)].saves[SyncSlot.consoleKey, default: [:]][SyncSlot.wiiMiis] = sidecar.miis
            }
        }
        if !sidecars.isEmpty { disk.journal.miiGenerations = sidecars.mapValues(\.generation) }
        for (id, generation) in disk.journal.extdataGenerations ?? [:] where (extdataCatalogs[id]?.generation ?? 0) < generation {
            throw SyncProblem("The cloud provider is still catching up with Nintendo 3DS extra data. Try again shortly.")
        }
        for (id, catalog) in extdataCatalogs {
            catalogs[id, default: SyncCatalog(writer: id)].saves[SyncSlot.consoleKey, default: [:]].merge(catalog.extdata) { _, latest in latest }
        }
        if !extdataCatalogs.isEmpty { disk.journal.extdataGenerations = extdataCatalogs.mapValues(\.generation) }
        if let previous = catalogs[writer] { own = previous }
    }

    private func publish(_ catalog: SyncCatalog, named name: String) async throws {
        let file = temp()
        try JSONEncoder().encode(catalog).write(to: file, options: .atomic)
        objects[name] = try await storage.upload(file, name: name, replacing: objects[name])
    }

    private func upload(_ files: [String: SyncBlob], urls: [String: URL], owner: UUID?, space: SaveSpace = .ordinary) async throws {
        for (key, blob) in files {
            try Task.checkCancellation()
            guard missing(blob, owner: owner, space: space) else { continue }
            let parts = SyncParts(name: blobName(blob, owner: owner, space: space), blob: blob)
            guard let url = urls[key] else { throw SyncProblem("A local sync file is missing.") }
            let snapshot = temp()
            defer { try? fm.removeItem(at: snapshot) }
            try fm.copyItem(at: url, to: snapshot)
            guard try SyncBlob.read(snapshot) == blob else { throw SyncProblem("A file changed during sync. Try again.") }
            if parts.count == 1 {
                objects[parts.name] = try await storage.upload(snapshot, name: parts.name, replacing: nil)
                continue
            }
            let input = try FileHandle(forReadingFrom: snapshot)
            defer { try? input.close() }
            for i in 0..<parts.count where objects[parts.name(i)] == nil {
                let file = temp()
                defer { try? fm.removeItem(at: file) }
                try Data().write(to: file)
                let output = try FileHandle(forWritingTo: file)
                defer { try? output.close() }
                try input.seek(toOffset: UInt64(i) * UInt64(SyncParts.size))
                try SyncParts.copy(parts.length(i), from: input, to: output)
                try output.close()
                objects[parts.name(i)] = try await storage.upload(file, name: parts.name(i), replacing: nil)
            }
        }
    }

    private func fetch(_ parts: SyncParts, index: Int, to url: URL) async throws {
        guard let object = objects[parts.name(index)] else {
            throw SyncProblem("Some cloud files have not arrived yet. Sync again when the provider has finished transferring them.")
        }
        try await storage.download(object, to: url)
    }

    private func assemble(_ parts: SyncParts, to destination: URL) async throws {
        try fm.createDirectory(at: partials, withIntermediateDirectories: true)
        let file = partials.appendingPathComponent(parts.name)
        if !fm.fileExists(atPath: file.path) { try Data().write(to: file) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        let bytes = try output.seekToEnd()
        if bytes != UInt64(parts.blob.size) {
            let completed = bytes > UInt64(parts.blob.size) ? 0 : Int(bytes / UInt64(SyncParts.size))
            let offset = UInt64(completed) * UInt64(SyncParts.size)
            try output.truncate(atOffset: offset)
            try output.seek(toOffset: offset)
            for i in completed..<parts.count {
                let part = temp()
                defer { try? fm.removeItem(at: part) }
                try await fetch(parts, index: i, to: part)
                guard try part.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(parts.length(i)) else {
                    throw SyncProblem("A cloud transfer part has an unexpected size.")
                }
                let input = try FileHandle(forReadingFrom: part)
                defer { try? input.close() }
                try SyncParts.copy(parts.length(i), from: input, to: output)
            }
        }
        try output.close()
        guard try SyncBlob.read(file) == parts.blob else {
            try fm.removeItem(at: file)
            throw SyncProblem("A downloaded file failed its checksum. The local copy was kept.")
        }
        try fm.moveItem(at: file, to: destination)
    }

    private func download(_ files: [String: SyncBlob], owner: UUID?, space: SaveSpace = .ordinary) async throws -> URL {
        let folder = temp()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (path, blob) in files {
            try Task.checkCancellation()
            guard SyncedGame.safePath(path) else { throw SyncProblem("Invalid file path in the cloud library.") }
            let url = folder.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Inline Mii revisions from earlier builds used the common save namespace.
            let sourceSpace: SaveSpace = space == .miis && missing(blob, owner: owner, space: .miis) ? .ordinary : space
            let parts = SyncParts(name: blobName(blob, owner: owner, space: sourceSpace), blob: blob)
            if parts.count > 1 { try await assemble(parts, to: url) }
            else {
                try await fetch(parts, index: 0, to: url)
                guard try SyncBlob.read(url) == blob else { throw SyncProblem("A downloaded file failed its checksum. The local copy was kept.") }
            }
        }
        return folder
    }

    private func heads(_ key: String, _ slot: String) -> [SaveRevision] {
        let others = catalogs.values.filter { $0.writer != writer }.compactMap { $0.saves[key]?[slot] }
        return SaveRevision.heads(others + [own.saves[key]?[slot]].compactMap { $0 })
    }

    /// A native VMU is identified by its Maple port. Each writer keeps v1 filenames on the wire,
    /// and this client compares the revisions under the filenames its own Flycast session opens.
    private func matchDreamcastVMUs(to games: [String: SyncedGame]) {
        for (id, catalog) in catalogs {
            for (key, group) in catalog.saves {
                guard let target = games[key], let local = target.dreamcastELFName,
                      let remote = catalog.games[key]?.dreamcastELFName, remote != local else { continue }
                var slots = group
                for port in ["A1", "A2", "B1", "B2", "C1", "C2", "D1", "D2"] {
                    let old = "dc-vmu/" + remote + "." + port + ".bin"
                    let new = "dc-vmu/" + local + "." + port + ".bin"
                    // A legacy backup may already contain both names. Preserve both histories.
                    if slots[new] == nil, let revision = slots.removeValue(forKey: old) { slots[new] = revision }
                }
                guard slots != group else { continue }
                catalogs[id]?.saves[key] = slots
                if id == writer {
                    own.saves[key] = slots
                    own.games[key] = target
                }
            }
        }
    }

    private func record(_ files: [String: SyncBlob], date: Date, key: String, slot: String, parents: [SaveRevision]) -> SaveRevision {
        var clock = SaveRevision.joinedClock(parents)
        clock[writer] = max(clock[writer, default: 0], own.saves[key]?[slot]?.clock[writer] ?? 0) + 1
        return SaveRevision(id: UUID(), writer: writer, deviceName: deviceName, clock: clock, date: date, files: files)
    }

    func run(store: LibraryStore, games: [Game], restoreRemoved: Bool, choice: SyncChoice?,
             status: @MainActor (String) -> Void) async throws -> [SyncConflict] {
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        try await readCatalogs()
        let original = own
        var library = catalogs.values.sorted { $0.writer.uuidString < $1.writer.uuidString }
            .reduce(into: [String: SyncedGame]()) { $0.merge($1.games) { first, _ in first } }
        var ids: [String: UUID] = [:]
        var local: [String: [String: SyncFiles]] = [:]
        let existing = Set(games.map(\.id))
        for game in games where !game.isDemo {
            await status(String(format: "Checking %@".localized, game.title))
            let (scanned, files) = try disk.rom(game)
            var entry = scanned
            // Independent imports match by contents. Preserve a deliberate second library entry
            // and its separate battery/slot namespace when this device has two copies of one ROM.
            entry.copyID = game.syncCopyID
            let reserved = disk.journal.installed[entry.key].map { $0 != game.id && existing.contains($0) } ?? false
            if ids[entry.key] != nil || reserved {
                entry.copyID = game.id
            }
            if let copyID = entry.copyID, copyID != game.syncCopyID {
                try await MainActor.run {
                    try Task.checkCancellation()
                    try store.markSyncCopy(copyID, for: game.id)
                }
            }
            let key = entry.key
            if files.blobs.values.contains(where: { missing($0, owner: nil) }) {
                await status(String(format: "Uploading %@".localized, game.title))
                try await upload(files.blobs, urls: files.urls, owner: nil)
            }
            if library[key] == nil {
                own.games[key] = entry
                library[key] = entry
            }
            if entry.dreamcastELFName != nil { library[key] = entry }
            if disk.journal.installed[key] != game.id { disk.journal.seen[key] = nil }
            ids[key] = game.id
            disk.journal.installed[key] = game.id
            local[key] = try disk.slots(for: game.id)
        }
        try disk.saveJournal()
        var downloads: [String: SyncedGame] = [:]
        for (key, entry) in library where ids[key] == nil {
            if disk.journal.installed[key] != nil && !restoreRemoved { continue }
            downloads[key] = entry
            if let previous = disk.journal.installed[key], !existing.contains(previous) {
                local[key] = try disk.slots(for: previous)
            } else {
                disk.journal.seen[key] = nil
                local[key] = [:]
            }
        }
        matchDreamcastVMUs(to: library)
        local[SyncSlot.consoleKey] = try disk.consoleSlots()
        var allSlots: [String: Set<String>] = [:]
        for (key, slots) in local {
            var names = Set(slots.keys)
            for catalog in catalogs.values { if let remote = catalog.saves[key] { names.formUnion(remote.keys) } }
            if let previous = disk.journal.seen[key] { names.formUnion(previous.keys) }
            allSlots[key] = names
            for name in names.sorted() {
                try Task.checkCancellation()
                let space = SaveSpace(slot: name)
                let current = slots[name] ?? SyncFiles()
                let base = disk.journal.seen[key]?[name]
                let versions = heads(key, name)
                let published = own.saves[key]?[name]
                if published?.files == current.blobs,
                   current.blobs.values.contains(where: { missing($0, owner: writer, space: space) }) {
                    try await upload(current.blobs, urls: current.urls, owner: writer, space: space)
                }
                let alreadyPublished = published.map { revision in
                    revision.files == current.blobs && !(base?.includes(revision) ?? false)
                } ?? false
                // An interrupted older build can leave an empty state marker. Keep it
                // distinct from a deletion so a valid cloud copy can restore this slot.
                if current.blobs != base?.files, SyncSlot.valid(name, files: current.blobs, game: key),
                   !current.blobs.isEmpty || base != nil,
                   !alreadyPublished, !versions.contains(where: { $0.files == current.blobs }) {
                    await status(String(format: "Uploading %@".localized, SyncSlot.title(name)))
                    try await upload(current.blobs, urls: current.urls, owner: writer, space: space)
                    own.games[key] = library[key]
                    own.saves[key, default: [:]][name] = record(current.blobs, date: current.blobs.isEmpty ? Date() : current.date,
                                                              key: key, slot: name, parents: [base].compactMap { $0 })
                }
                if let choice, choice.conflict.game == key, choice.conflict.slot == name {
                    let versions = heads(key, name)
                    guard Set(versions.map(\.id)) == choice.conflict.heads,
                          let selected = versions.first(where: { $0.id == choice.versionID }) else { continue }
                    if selected.writer != writer {
                        let folder = try await download(selected.files, owner: selected.writer, space: space)
                        defer { try? fm.removeItem(at: folder) }
                        let urls = selected.files.keys.reduce(into: [String: URL]()) { $0[$1] = folder.appendingPathComponent($1) }
                        try await upload(selected.files, urls: urls, owner: writer, space: space)
                    }
                    own.games[key] = library[key]
                    own.saves[key, default: [:]][name] = record(selected.files, date: selected.date, key: key, slot: name, parents: versions)
                }
            }
        }
        // All referenced objects exist before publishing. An interrupted pass can safely retry.
        if let revision = own.miis, sidecars[writer]?.miis != revision {
            // A writer upgrading an existing inline backup may have only its old cloud copy.
            // Protect it from an older build retiring an ordinary save with the same digest.
            if revision.files.values.contains(where: { missing($0, owner: writer, space: .miis) }) {
                let folder = try await download(revision.files, owner: writer, space: .miis)
                let urls = revision.files.mapValues { _ in folder.appendingPathComponent("save") }
                try await upload(revision.files, urls: urls, owner: writer, space: .miis)
            }
            let catalog = SyncCatalog(miis: revision)
            try await publish(catalog, named: catalog.miiCatalogName)
            if disk.journal.miiGenerations == nil { disk.journal.miiGenerations = [:] }
            disk.journal.miiGenerations?[writer] = catalog.generation
            try disk.saveJournal()
        }
        if !own.extdata.isEmpty, own.extdata != extdataCatalogs[writer]?.extdata {
            let previous = extdataCatalogs[writer]?.generation ?? 0
            guard previous < UInt64.max - 1 else { throw SyncProblem("This device's Nintendo 3DS catalog is full.") }
            let catalog = own.extdataCatalog(generation: previous + 1)
            try await publish(catalog, named: catalog.extdataName)
            if disk.journal.extdataGenerations == nil { disk.journal.extdataGenerations = [:] }
            disk.journal.extdataGenerations?[writer] = catalog.generation
            try disk.saveJournal()
        }
        if own.ordinary != original.ordinary || ownInlineMiis != nil {
            own.generation += 1
            try await publish(own.ordinary, named: own.name)
            disk.journal.generations[writer] = own.generation
            try disk.saveJournal()
        }
        var conflicts: [SyncConflict] = []
        // Apply progress for installed games first. A missing or very large remote disc cannot
        // hold back the publication of a battery save the player just made on this device.
        let keys = allSlots.keys.sorted { (downloads[$0] == nil ? 0 : 1, $0) < (downloads[$1] == nil ? 0 : 1, $1) }
        for key in keys {
            if let entry = downloads[key] {
                await status(String(format: "Downloading %@".localized, entry.title))
                let staging = try await download(entry.files, owner: nil)
                let previous = disk.journal.installed[key]
                let game = try await MainActor.run {
                    try Task.checkCancellation()
                    return try store.installSyncedGame(entry, from: staging, reusing: previous)
                }
                ids[key] = game.id
                disk.journal.installed[key] = game.id
                try disk.saveJournal()
            }
            for name in allSlots[key, default: []].sorted() {
                try Task.checkCancellation()
                let versions = heads(key, name)
                guard var winner = versions.first else { continue }
                let current = local[key]?[name]?.blobs ?? [:]
                if !versions.allSatisfy({ $0.files == winner.files }) {
                    let title = library[key]?.title ?? "Console storage"
                    conflicts.append(SyncConflict(game: key, slot: name, title: title, versions: versions))
                    if let match = versions.first(where: { $0.files == current }) { disk.journal.seen[key, default: [:]][name] = match }
                    continue
                }
                winner.clock = SaveRevision.joinedClock(versions)
                if winner.files != current {
                    await status(String(format: "Restoring %@".localized, SyncSlot.title(name)))
                    let staging = try await download(winner.files, owner: winner.writer, space: SaveSpace(slot: name))
                    defer { try? fm.removeItem(at: staging) }
                    let id = ids[key]
                    let version = winner
                    try await MainActor.run {
                        try Task.checkCancellation()
                        try disk.installSlot(name, gameID: id, revision: version, staged: staging)
                    }
                    disk.journal.seen[key, default: [:]][name] = winner
                    try disk.saveJournal()
                } else { disk.journal.seen[key, default: [:]][name] = winner }
            }
        }
        disk.finishScan()
        try disk.saveJournal()
        // Only retire this installation's superseded save data, after publishing its replacement.
        // ROM objects are shared. No other device ever references this writer's private save blobs in its catalog.
        func references(_ catalog: SyncCatalog) -> Set<String> {
            Set(catalog.saves.values.flatMap { slots in
                slots.flatMap { slot, revision in revision.files.values.map { blobName($0, owner: writer, space: SaveSpace(slot: slot)) } }
            })
        }
        var previous = references(original)
        if let inline = ownInlineMiis { previous.formUnion(inline.files.values.map { blobName($0, owner: writer) }) }
        let retired = previous.subtracting(references(own))
        for object in objects.values where retired.contains(String(object.name.prefix { $0 != "." })) {
            try Task.checkCancellation()
            let suffix = object.name.drop { $0 != "." }
            if suffix.isEmpty || (suffix.hasPrefix(".part-") && Int(suffix.dropFirst(6)) != nil) { try await storage.remove(object) }
        }
        try? fm.removeItem(at: partials)
        return conflicts.sorted { ($0.title, $0.slot) < ($1.title, $1.slot) }
    }
}
