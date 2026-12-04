import Foundation

/// 3DS installable packages (.cia) that aren't games: updates and DLC. Texel installs them into the virtual SD card
/// of the 3DS core (Azahar), where the core finds them when it starts the game, the same as a real 3DS. Also the
/// game's own save data, which players can export and import in Checkpoint's layout (the save archive's files).
enum N3DSPackage {
    enum Kind: Equatable {
        case game
        /// An update for the game whose title ID is `base`.
        case update(base: UInt64)
        /// Downloadable content for the game whose title ID is `base`.
        case addOn(base: UInt64)
        /// A system title, theme or other package Texel can't use (its title ID's category).
        case unusable(category: UInt32)
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The title ID's high half for each kind of title (3DS title ID categories).
    private static let gameHigh: UInt64 = 0x0004_0000, updateHigh: UInt64 = 0x0004_000E, addOnHigh: UInt64 = 0x0004_008C

    /// What a 3DS file is, or nil when it can't be read as one.
    static func kind(of url: URL) -> Kind? {
        guard let (format, titleID) = inspect(url) else { return nil }
        return kind(isCIA: format == N3DS_FORMAT_CIA, titleID: titleID)
    }

    /// The kind from the title ID's category (its high half); only a .cia can be an update or DLC.
    static func kind(isCIA: Bool, titleID: UInt64) -> Kind {
        guard isCIA else { return .game }
        let low = titleID & 0xFFFF_FFFF
        // 00040000 games, 00040002 demos; 0004000E updates; 0004008C DLC. Anything else (system titles, themes,
        // applets) can't be played or installed for a game.
        if titleID >> 32 == 0x0004_0002 { return .game }
        switch titleID >> 32 {
        case updateHigh: return .update(base: gameHigh << 32 | low)
        case addOnHigh: return .addOn(base: gameHigh << 32 | low)
        case gameHigh: return .game
        default: return .unusable(category: UInt32(titleID >> 32))
        }
    }

    /// The game's title ID (the program ID of its first program) from a .3ds/.cci/.cxi/.cia file.
    static func titleID(of url: URL) -> UInt64? {
        guard let (_, id) = inspect(url), id != 0 else { return nil }
        return id
    }

    private static func inspect(_ url: URL) -> (n3ds_format, UInt64)? {
        var info = n3ds_file_info()
        var error = n3ds_error()
        guard n3ds_inspect(url.path, &info, &error) == N3DS_OK else { return nil }
        return (info.format, info.title_id)
    }

    // MARK: Installing

    /// The core's user folder (`<system dir>/Azahar/`), which holds its virtual SD card and NAND.
    static var coreUserDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "System/Azahar", directoryHint: .isDirectory)
    }

    /// Installs a .cia update or DLC. Encrypted packages are decrypted first with the player's aes_keys.txt (into a
    /// temporary copy). Blocks; call it off the main thread. Throws with a message for the player.
    static func install(_ cia: URL, keysFile: URL = SystemFile.n3dsKeysFile, seedsFile: URL? = nil,
                        userDirectory: URL = coreUserDirectory) throws {
        let fm = FileManager.default
        let needed = spaceNeeded(toInstall: cia)
        if let free = freeSpace(), free < needed {
            throw Failure(message: String(format: "Not enough free space to install this. It needs about %@ free.".localized,
                                          ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)))
        }
        var source = cia
        var temporary: URL?
        defer { if let temporary { try? fm.removeItem(at: temporary) } }
        if N3DSContent.isEncrypted(cia) {
            guard fm.fileExists(atPath: keysFile.path) else {
                throw Failure(message: "This 3DS update or DLC is encrypted. Add your aes_keys.txt in Settings › System files › Nintendo 3DS, then add it again.".localized)
            }
            let output = fm.temporaryDirectory.appending(path: "texel-cia-\(UUID().uuidString).cia")
            temporary = output
            var keys: OpaquePointer?
            var error = n3ds_error()
            guard n3ds_keys_load_file(keysFile.path, &keys, &error) == N3DS_OK, let keys else {
                throw Failure(message: error.text)
            }
            defer { n3ds_keys_free(keys) }
            let seeds = seedsFile.flatMap { fm.fileExists(atPath: $0.path) ? $0.path : nil }
            guard n3ds_decrypt_cia(cia.path, output.path, N3DS_CIA_OUTPUT_CIA, keys, seeds, nil, nil, &error) == N3DS_OK else {
                throw Failure(message: error.text)
            }
            source = output
        }
        try fm.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        let status = try coreInstall(source, userDirectory: userDirectory)
        guard status == 0 else {
            switch status {
            case 5: throw Failure(message: "This 3DS update or DLC is still encrypted. Check that your aes_keys.txt is complete.".localized)
            case 4: throw Failure(message: "This file isn't a 3DS update or DLC Texel can install.".localized)
            default: throw Failure(message: String(format: "The 3DS update couldn’t be installed (error %lld).".localized, Int64(status)))
            }
        }
    }

    private typealias InstallFunction = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?,
        (@convention(c) (UnsafeMutableRawPointer?, UInt64, UInt64) -> Void)?, UnsafeMutableRawPointer?) -> Int32

    /// Calls the 3DS core's installer (Azahar patch 0012), the same code as Azahar's own "Install CIA".
    private static func coreInstall(_ cia: URL, userDirectory: URL) throws -> Int32 {
        let path = (Bundle.main.privateFrameworksPath ?? "") + "/azahar_libretro.framework/azahar_libretro"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL),
              let symbol = dlsym(handle, "texel_azahar_install_cia") else {
            throw Failure(message: "The 3DS core couldn’t be loaded.".localized)
        }
        let install = unsafeBitCast(symbol, to: InstallFunction.self)
        return userDirectory.path.withCString { dir in cia.path.withCString { file in install(dir, file, nil, nil) } }
    }

    /// The installed update's title folder for a game, when one is installed.
    static func installedUpdate(forGame base: UInt64, userDirectory: URL = coreUserDirectory) -> URL? {
        let low = String(format: "%08x", UInt32(base & 0xFFFF_FFFF))
        for root in sdmcTitleRoots(userDirectory) {
            let folder = root.appending(path: "0004000e/\(low)", directoryHint: .isDirectory)
            if FileManager.default.fileExists(atPath: folder.appending(path: "content").path) { return folder }
        }
        return nil
    }

    // MARK: Saves

    /// `sdmc/Nintendo 3DS/<id0>/<id1>/title`, for each id pair present (Azahar uses zeros).
    static func sdmcTitleRoots(_ userDirectory: URL) -> [URL] {
        let fm = FileManager.default
        let base = userDirectory.appending(path: "sdmc/Nintendo 3DS", directoryHint: .isDirectory)
        var roots: [URL] = []
        for id0 in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] where id0.count == 32 {
            for id1 in (try? fm.contentsOfDirectory(atPath: base.appending(path: id0).path)) ?? [] where id1.count == 32 {
                roots.append(base.appending(path: "\(id0)/\(id1)/title", directoryHint: .isDirectory))
            }
        }
        if roots.isEmpty {
            let zeros = String(repeating: "0", count: 32)
            roots.append(base.appending(path: "\(zeros)/\(zeros)/title", directoryHint: .isDirectory))
        }
        return roots
    }

    /// The folder holding the game's save archive files (Azahar: `title/00040000/<low>/data/00000001`).
    static func saveFolder(forGame titleID: UInt64, userDirectory: URL = coreUserDirectory) -> URL {
        let high = String(format: "%08x", UInt32(titleID >> 32))
        let low = String(format: "%08x", UInt32(titleID & 0xFFFF_FFFF))
        let roots = sdmcTitleRoots(userDirectory)
        let candidates = roots.map { $0.appending(path: "\(high)/\(low)/data/00000001", directoryHint: .isDirectory) }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) } ?? candidates[0]
    }

    static func hasSave(forGame titleID: UInt64, userDirectory: URL = coreUserDirectory) -> Bool {
        let folder = saveFolder(forGame: titleID, userDirectory: userDirectory)
        return !((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty
    }

    /// Copies the game's save files into a new folder named after the game, ready to share or save to Files. The
    /// folder holds the save archive's own files, as Checkpoint and JKSM back them up on a 3DS.
    static func exportSave(forGame titleID: UInt64, named name: String, userDirectory: URL = coreUserDirectory) throws -> URL {
        let fm = FileManager.default
        let source = saveFolder(forGame: titleID, userDirectory: userDirectory)
        guard hasSave(forGame: titleID, userDirectory: userDirectory) else {
            throw Failure(message: "This game has no save yet. Play it and save in the game first.".localized)
        }
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let parent = fm.temporaryDirectory.appending(path: "texel-3ds-save-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = parent.appending(path: "\(safe) save", directoryHint: .isDirectory)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.copyItem(at: source, to: folder)
        return folder
    }

    /// Replaces the game's save with the files in `picked`: a folder of save files (Checkpoint, JKSM or another
    /// emulator), a folder that contains `00000001`, or a single save file. The current save is kept as
    /// `00000001.before-import` beside it. Call it while the game isn't running.
    static func importSave(from picked: URL, forGame titleID: UInt64, userDirectory: URL = coreUserDirectory) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: picked.path, isDirectory: &isDirectory) else {
            throw Failure(message: "The save couldn’t be read.".localized)
        }
        var files = picked
        if isDirectory.boolValue {
            let inner = picked.appending(path: "00000001", directoryHint: .isDirectory)
            if fm.fileExists(atPath: inner.path) { files = inner }
            let contents = (try? fm.contentsOfDirectory(atPath: files.path))?.filter { !$0.hasPrefix(".") } ?? []
            guard !contents.isEmpty else { throw Failure(message: "That folder is empty.".localized) }
        }
        let destination = saveFolder(forGame: titleID, userDirectory: userDirectory)
        let backup = destination.deletingLastPathComponent().appending(path: "00000001.before-import", directoryHint: .isDirectory)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
            try fm.moveItem(at: destination, to: backup)
        }
        do {
            if isDirectory.boolValue {
                try fm.copyItem(at: files, to: destination)
            } else {
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                try fm.copyItem(at: picked, to: destination.appending(path: picked.lastPathComponent))
            }
        } catch {
            try? fm.removeItem(at: destination)
            if fm.fileExists(atPath: backup.path) { try? fm.moveItem(at: backup, to: destination) }
            throw error
        }
    }
}

// MARK: Damaged files, space, extra data

extension N3DSPackage {
    /// False when a 3DS file is shorter than its own header says (a copy cut short, or damaged); nil when the file
    /// isn't a cartridge image, program or .cia at all. Trimmed cartridge images are fine: only the partitions have to
    /// be there, not the unused space after them.
    static func isComplete(_ url: URL) -> Bool? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        func read(_ offset: UInt64, _ count: Int) -> [UInt8]? {
            guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: count),
                  data.count == count else { return nil }
            return [UInt8](data)
        }
        func le32(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(b[i]) | UInt64(b[i + 1]) << 8 | UInt64(b[i + 2]) << 16 | UInt64(b[i + 3]) << 24 }
        func le64(_ b: [UInt8], _ i: Int) -> UInt64 { le32(b, i) | le32(b, i + 4) << 32 }
        guard let head = read(0, 0x200) else { return size > 0 ? false : nil }
        let magic = String(bytes: head[0x100..<0x104], encoding: .ascii)
        if magic == "NCSD" {
            // Partition table at 0x120: 8 × (offset, size) in 0x200-byte units.
            var end: UInt64 = 0
            for i in 0..<8 {
                let offset = le32(head, 0x120 + i * 8), length = le32(head, 0x124 + i * 8)
                if length > 0 { end = max(end, (offset + length) * 0x200) }
            }
            return end > 0 && size >= end
        }
        if magic == "NCCH" { return size >= le32(head, 0x104) * 0x200 }
        // A .cia: header size 0x2020, then certificate chain, ticket, TMD, contents and meta, each 64-byte aligned.
        let headerSize = le32(head, 0)
        guard headerSize == 0x2020 else { return nil }
        func align(_ value: UInt64) -> UInt64 { (value + 63) & ~63 }
        let cert = le32(head, 8), ticket = le32(head, 0xC), tmd = le32(head, 0x10), meta = le32(head, 0x14)
        let content = le64(head, 0x18)
        let body = align(headerSize) + align(cert) + align(ticket) + align(tmd) + content
        return size >= (meta > 0 ? align(body) + meta : body)
    }

    /// Free space on the volume holding the app's data, in bytes.
    static func freeSpace() -> Int64? {
        let values = try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Space an install needs: the installed copy, plus a decrypted copy while an encrypted package is decrypted.
    static func spaceNeeded(toInstall cia: URL) -> Int64 {
        let size = Int64((try? cia.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        return (N3DSContent.isEncrypted(cia) ? 2 : 1) * size + 64 << 20
    }

    // MARK: Extra data

    /// The game's extra data ID read from its program header (the decrypted program's extended header), or nil.
    static func extDataID(inGameFile url: URL) -> UInt64? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        func read(_ offset: UInt64, _ count: Int) -> [UInt8]? {
            guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: count),
                  data.count == count else { return nil }
            return [UInt8](data)
        }
        guard let head = read(0, 0x200) else { return nil }
        var ncch: UInt64 = 0
        if String(bytes: head[0x100..<0x104], encoding: .ascii) == "NCSD" {
            ncch = (UInt64(head[0x120]) | UInt64(head[0x121]) << 8 | UInt64(head[0x122]) << 16 | UInt64(head[0x123]) << 24) * 0x200
        }
        guard let header = read(ncch, 0x200), String(bytes: header[0x100..<0x104], encoding: .ascii) == "NCCH",
              header[0x18F] & 0x04 != 0, // NoCrypto: the extended header is readable
              let exheader = read(ncch + 0x200, 0x400) else { return nil }
        let id = (0..<8).reduce(UInt64(0)) { $0 | UInt64(exheader[0x230 + $1]) << (8 * UInt64($1)) }
        return id == 0 ? nil : id
    }

    /// The game's extra data folder (the archive's user files), when the game has created it. Azahar names it
    /// `extdata/00000000/<ID>/user` under the virtual SD card, with the ID in capitals.
    static func extDataFolder(forGame titleID: UInt64, gameFile: URL?, userDirectory: URL = coreUserDirectory) -> URL? {
        var ids: [UInt64] = []
        if let gameFile, let id = extDataID(inGameFile: gameFile) { ids.append(id) }
        ids.append((titleID & 0xFFFF_FFFF) >> 8) // most games use the middle of their title ID
        let fm = FileManager.default
        for root in sdmcTitleRoots(userDirectory).map({ $0.deletingLastPathComponent().appending(path: "extdata", directoryHint: .isDirectory) }) {
            for id in ids {
                for name in [String(format: "%08X", UInt32(id & 0xFFFF_FFFF)), String(format: "%08x", UInt32(id & 0xFFFF_FFFF))] {
                    let user = root.appending(path: "00000000/\(name)/user", directoryHint: .isDirectory)
                    if fm.fileExists(atPath: user.path) { return user }
                }
            }
        }
        return nil
    }

    static func exportExtData(forGame titleID: UInt64, gameFile: URL?, named name: String,
                              userDirectory: URL = coreUserDirectory) throws -> URL {
        let fm = FileManager.default
        guard let source = extDataFolder(forGame: titleID, gameFile: gameFile, userDirectory: userDirectory) else {
            throw Failure(message: "This game has no extra data yet. Play it first.".localized)
        }
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let parent = fm.temporaryDirectory.appending(path: "texel-3ds-extdata-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = parent.appending(path: "\(safe) extra data", directoryHint: .isDirectory)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.copyItem(at: source, to: folder)
        return folder
    }

    /// Replaces the game's extra data with the files in `picked` (Checkpoint's extra data backup: the archive's
    /// files). The game must have created its extra data once, so the archive exists. The current files are kept as
    /// `user.before-import`.
    static func importExtData(from picked: URL, forGame titleID: UInt64, gameFile: URL?,
                              userDirectory: URL = coreUserDirectory) throws {
        let fm = FileManager.default
        guard let destination = extDataFolder(forGame: titleID, gameFile: gameFile, userDirectory: userDirectory) else {
            throw Failure(message: "Start the game once so it creates its extra data, then import.".localized)
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: picked.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure(message: "Choose the folder with the extra data files.".localized)
        }
        var files = picked
        let inner = picked.appending(path: "user", directoryHint: .isDirectory)
        if fm.fileExists(atPath: inner.path) { files = inner }
        guard !(((try? fm.contentsOfDirectory(atPath: files.path)) ?? []).filter { !$0.hasPrefix(".") }).isEmpty else {
            throw Failure(message: "That folder is empty.".localized)
        }
        let backup = destination.deletingLastPathComponent().appending(path: "user.before-import", directoryHint: .isDirectory)
        if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
        try fm.moveItem(at: destination, to: backup)
        do {
            try fm.copyItem(at: files, to: destination)
        } catch {
            try? fm.removeItem(at: destination)
            try? fm.moveItem(at: backup, to: destination)
            throw error
        }
    }
}

private extension n3ds_error {
    var text: String {
        withUnsafeBytes(of: message) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}
