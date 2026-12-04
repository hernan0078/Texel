import Foundation

/// Tells a Switch game package from its update or add-on content (DLC), and installs both where the Switch core
/// looks for them. Some eShop base packages ("sparse" ones, such as Hollow Knight v327680) keep part of the
/// program only in the update, so they don't start until it is installed.
enum SwitchPackage {
    enum Kind: Equatable {
        case game
        /// An update; `base` is the title ID of the game it belongs to.
        case update(base: UInt64)
        /// Add-on content (DLC); `base` is the title ID of the game it belongs to.
        case addOn(base: UInt64)
    }

    /// What an .nsp holds, from the title ID in its file name or in its ticket's name. Nil when neither is there,
    /// which is treated as a game, as before.
    static func kind(of url: URL) -> Kind? {
        guard url.pathExtension.lowercased() == "nsp", let id = titleID(of: url) else { return nil }
        return kind(forTitleID: id)
    }

    /// Switch title IDs: a game's ID is a multiple of 0x2000, its update adds 0x800 and its add-ons 0x1001 and up
    /// ("…D48000", "…D48800", "…D49001").
    static func kind(forTitleID id: UInt64) -> Kind {
        switch id & 0x1FFF {
        case 0x000: .game
        case 0x800: .update(base: id & ~0x1FFF)
        default: .addOn(base: id & ~0x1FFF)
        }
    }

    static func titleID(of url: URL) -> UInt64? {
        titleID(inName: url.lastPathComponent) ?? packageFileNames(url).lazy.compactMap(titleID(inTicketName:)).first
    }

    /// Dump tools name packages like "Game [0100633007D48800][v589824].nsp".
    static func titleID(inName name: String) -> UInt64? {
        guard let match = name.range(of: #"\[(01[0-9A-Fa-f]{14})\]"#, options: .regularExpression) else { return nil }
        return UInt64(name[match].dropFirst().dropLast(), radix: 16)
    }

    /// A ticket is named after its rights ID, which starts with the title ID: "0100633007d488000000000000000005.tik".
    static func titleID(inTicketName name: String) -> UInt64? {
        guard name.lowercased().hasSuffix(".tik"), name.count == 36 else { return nil }
        return UInt64(name.prefix(16), radix: 16)
    }

    /// The file names inside an .nsp, which is a PFS0 container with a plain header.
    static func packageFileNames(_ url: URL) -> [String] {
        guard let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 16), header.count == 16,
              header.prefix(4) == Data("PFS0".utf8) else { return [] }
        func u32(_ data: Data, _ at: Int) -> Int {
            data.subdata(in: at..<at + 4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        }
        let count = u32(header, 4), tableSize = u32(header, 8)
        guard count > 0, count < 4096, tableSize < 1 << 20,
              let body = try? file.read(upToCount: count * 24 + tableSize), body.count == count * 24 + tableSize else { return [] }
        let table = body.subdata(in: count * 24..<body.count)
        return (0..<count).compactMap { index in
            let start = u32(body, index * 24 + 16)
            guard start < table.count else { return nil }
            let end = table[start...].firstIndex(of: 0) ?? table.endIndex
            return String(data: table.subdata(in: start..<end), encoding: .utf8)
        }
    }

    /// Whether an .nsp holds every byte its header lists: false when the file ends before its last entry (an
    /// interrupted download or copy), nil when it isn't an .nsp Texel can read. A player's 3.25 GiB "Super Mario
    /// Galaxy" .nsp (2 Dec 2026) imported fine and then failed in the engine with a signature error.
    static func isComplete(_ url: URL) -> Bool? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 16), header.count == 16,
              header.prefix(4) == Data("PFS0".utf8) else { return nil }
        func u32(_ data: Data, _ at: Int) -> UInt64 {
            data.subdata(in: at..<at + 4).withUnsafeBytes { UInt64(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        }
        func u64(_ data: Data, _ at: Int) -> UInt64 {
            data.subdata(in: at..<at + 8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        }
        let count = Int(u32(header, 4)), tableSize = Int(u32(header, 8))
        guard count > 0, count < 4096, tableSize < 1 << 20,
              let entries = try? file.read(upToCount: count * 24), entries.count == count * 24,
              let size = try? file.seekToEnd() else { return nil }
        let dataStart = UInt64(16 + count * 24 + tableSize)
        let end = (0..<count).reduce(dataStart) { end, index in
            let (offset, length) = (u64(entries, index * 24), u64(entries, index * 24 + 8))
            let (sum, overflow) = offset.addingReportingOverflow(length)
            return overflow ? UInt64.max : max(end, dataStart &+ sum)
        }
        return size >= end
    }

    // MARK: Installing updates

    static func metadataURL(forGame base: UInt64, in data: URL = SwitchCore.dataDirectory) -> URL {
        data.appending(path: "games/\(hex(base))/updates.json")
    }

    /// The name the update's file had when it was added, kept for the game's page (the file itself is renamed).
    private static func updateNameURL(forGame base: UInt64, in data: URL) -> URL {
        data.appending(path: "games/\(hex(base))/update-name.txt")
    }

    /// Moves the update into Texel's Switch folder and points the game at it, replacing any earlier update.
    static func installUpdate(_ file: URL, base: UInt64, in data: URL = SwitchCore.dataDirectory) throws {
        let fm = FileManager.default
        let folder = data.appending(path: "updates", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "\(hex(base)).nsp"
        let destination = folder.appending(path: name)
        let original = file.lastPathComponent
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: file, to: destination)
        // The core reads this with snake_case names and joins the path to its data folder.
        let relative = "updates/\(name)"
        let metadata = try JSONSerialization.data(withJSONObject: ["selected": relative, "paths": [relative]],
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let url = metadataURL(forGame: base, in: data)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try metadata.write(to: url, options: .atomic)
        try? Data(original.utf8).write(to: updateNameURL(forGame: base, in: data), options: .atomic)
    }

    struct InstalledUpdate: Equatable {
        let file: URL
        /// The file name it was added under ("Game [0100…800][v65536].nsp"); nil for updates added before 1.0.5.
        let name: String?
    }

    /// The update the game starts with, if its file is still there.
    static func installedUpdate(forGame base: UInt64, in data: URL = SwitchCore.dataDirectory) -> InstalledUpdate? {
        guard let json = try? Data(contentsOf: metadataURL(forGame: base, in: data)),
              let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let selected = object["selected"] as? String, !selected.isEmpty else { return nil }
        let file = data.appending(path: selected)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let name = (try? String(contentsOf: updateNameURL(forGame: base, in: data), encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
        return InstalledUpdate(file: file, name: name)
    }

    /// Takes the update off: the game starts as its base version again.
    static func removeUpdate(forGame base: UInt64, in data: URL = SwitchCore.dataDirectory) {
        let fm = FileManager.default
        if let update = installedUpdate(forGame: base, in: data) { try? fm.removeItem(at: update.file) }
        try? fm.removeItem(at: metadataURL(forGame: base, in: data))
        try? fm.removeItem(at: updateNameURL(forGame: base, in: data))
    }

    /// Whether the library holds the game an update or DLC belongs to. Nil when a Switch game in the library has no
    /// readable title ID (an .xci, or a renamed file with no ticket), so Texel can't tell.
    static func libraryHasGame(_ base: UInt64, switchGameFiles: [URL]) -> Bool? {
        var unknown = false
        for file in switchGameFiles {
            guard let id = titleID(of: file) else { unknown = true; continue }
            if id & ~0x1FFF == base { return true }
        }
        return unknown ? nil : false
    }

    // MARK: Installing add-on content (DLC)

    static func addOnListURL(forGame base: UInt64, in data: URL = SwitchCore.dataDirectory) -> URL {
        data.appending(path: "games/\(hex(base))/dlc.json")
    }

    struct AddOnError: LocalizedError {
        var errorDescription: String? { "This DLC package has no content to install.".localized }
    }

    /// Moves a DLC package into Texel's Switch folder and adds it to the game's DLC list, which the core reads when
    /// the game starts (Ryujinx's dlc.json: one entry per package, listing its content archives). A package for the
    /// same DLC replaces the earlier one. Returns how many DLC the game now has.
    @discardableResult
    static func installAddOn(_ file: URL, titleID: UInt64, base: UInt64, in data: URL = SwitchCore.dataDirectory) throws -> Int {
        // The content archives, without the metadata one (".cnmt.nca") that every package carries.
        let contents = packageFileNames(file).filter {
            let name = $0.lowercased()
            return name.hasSuffix(".nca") && !name.hasSuffix(".cnmt.nca")
        }
        guard !contents.isEmpty else { throw AddOnError() }
        let fm = FileManager.default
        let folder = data.appending(path: "dlc", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "\(hex(titleID)).nsp"
        let destination = folder.appending(path: name)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: file, to: destination)

        let relative = "dlc/\(name)"
        var entries = installedAddOns(forGame: base, in: data).filter { $0.path != relative }
        entries.append(.init(path: relative, contents: contents, titleID: titleID))
        entries.sort { $0.titleID < $1.titleID }
        let url = addOnListURL(forGame: base, in: data)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(addOnList(entries).utf8).write(to: url, options: .atomic)
        return entries.count
    }

    struct AddOn: Equatable {
        let path: String
        let contents: [String]
        let titleID: UInt64
    }

    /// The game's DLC list as Texel wrote it (an unreadable list counts as empty).
    static func installedAddOns(forGame base: UInt64, in folder: URL = SwitchCore.dataDirectory) -> [AddOn] {
        guard let data = try? Data(contentsOf: addOnListURL(forGame: base, in: folder)),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let path = entry["path"] as? String, let ncas = entry["dlc_nca_list"] as? [[String: Any]] else { return nil }
            let contents = ncas.compactMap { ($0["path"] as? String).map { String($0.drop { $0 == "/" }) } }
            let id = ncas.first.flatMap { ($0["title_id"] as? NSNumber)?.uint64Value } ?? 0
            return AddOn(path: path, contents: contents, titleID: id)
        }
    }

    /// Written by hand so 64-bit title IDs keep every digit (the core reads them as unsigned 64-bit numbers).
    static func addOnList(_ entries: [AddOn]) -> String {
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let items = entries.map { entry in
            let ncas = entry.contents.map { content in
                "      {\n        \"path\": \(quoted("/" + content)),\n        \"title_id\": \(entry.titleID),\n        \"is_enabled\": true\n      }"
            }.joined(separator: ",\n")
            return "  {\n    \"path\": \(quoted(entry.path)),\n    \"dlc_nca_list\": [\n\(ncas)\n    ]\n  }"
        }
        return "[\n" + items.joined(separator: ",\n") + "\n]\n"
    }

    /// Takes every DLC of the game off, files and list.
    static func removeAddOns(forGame base: UInt64, in data: URL = SwitchCore.dataDirectory) {
        let fm = FileManager.default
        for addOn in installedAddOns(forGame: base, in: data) { try? fm.removeItem(at: data.appending(path: addOn.path)) }
        try? fm.removeItem(at: addOnListURL(forGame: base, in: data))
    }

    static func hasUpdate(forGame base: UInt64) -> Bool {
        FileManager.default.fileExists(atPath: metadataURL(forGame: base).path)
    }

    private static func hex(_ id: UInt64) -> String { String(format: "%016llx", id) }
}
