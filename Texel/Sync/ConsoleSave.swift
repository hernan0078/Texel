import Foundation

/// Several cores store their saves beside firmware and system files. Select only their card or
/// title-save locations. Each PSP save, for example, can change independently on two devices.
struct ConsoleSave {
    enum Component {
        case literal(String), name, hex(Int), oneOf([String]), extensionOf([String]), vitaTitle
        func matches(_ name: String) -> Bool {
            switch self {
            case .literal(let exact): return name == exact
            case .name: return true
            case .hex(let length): return name.utf8.count == length && name.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
            case .oneOf(let names): return names.contains(name.lowercased())
            case .extensionOf(let extensions): return extensions.contains((name as NSString).pathExtension.lowercased())
            case .vitaTitle:
                // The Vita core mounts savedata0: by the TITLE_ID from param.sfo.
                return (1...32).contains(name.utf8.count) && name.utf8.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
                }
            }
        }
    }

    let id: String
    let title: String
    let root: String
    let path: [Component]
    let singleFile: Bool

    static let rules = [
        Self(id: "ps2-card", title: "PS2 memory card", root: "System/pcsx2/memcards", path: [.extensionOf(["ps2", "mcd", "bin"])], singleFile: true),
        Self(id: "ps2-folder", title: "PS2 folder card", root: "System/pcsx2/memcards", path: [.name], singleFile: false),
        Self(id: "psp", title: "PSP save", root: "System/PSP/SAVEDATA", path: [.name], singleFile: false),
        Self(id: "vita", title: "Vita save", root: "System/VitaSaves", path: [.vitaTitle], singleFile: false),
        // The Wii U core keeps its console storage in mlc01 inside its data folder (checked on the iPhone 18 Pro,
        // 28 Nov 2026: Super Mario 3D World's save is at WiiU/mlc/mlc01/usr/save/00050000/10145c00).
        Self(id: "wiiu", title: "Wii U save", root: "WiiU/mlc/mlc01/usr/save", path: [.oneOf(["00050000", "00050002", "0005000c", "0005000e"]), .hex(8)], singleFile: false),
        Self(id: "gc-card", title: "GameCube memory card", root: "System/User/GC", path: [.extensionOf(["raw", "gcp"])], singleFile: true),
        Self(id: "gc-gci", title: "GameCube save", root: "System/User/GC", path: [.name, .name, .extensionOf(["gci"])], singleFile: true),
        Self(id: "wii", title: "Wii save", root: "System/User/Wii/title", path: [.oneOf(["00010000", "00010001", "00010004", "00010005"]), .hex(8), .literal("data")], singleFile: false),
        // Dolphin keeps the characters referenced by game saves in one shared NAND file.
        Self(id: "wii-miis", title: "Wii Mii characters", root: "System/User/Wii/shared2/menu/FaceLib", path: [.literal("RFL_DB.dat")], singleFile: true),
        Self(id: "3ds-extdata", title: "Nintendo 3DS extra data", root: "System/Azahar/sdmc/Nintendo 3DS",
             path: [.hex(32), .hex(32), .literal("extdata"), .hex(8), .hex(8)], singleFile: false),
        Self(id: "3ds", title: "Nintendo 3DS save", root: "System/Azahar/sdmc/Nintendo 3DS",
             path: [.hex(32), .hex(32), .literal("title"), .oneOf(["00040000", "00040002", "0004000e"]), .hex(8), .literal("data")], singleFile: false)
    ]

    /// Catalog slots belong to the ROM fingerprint. Resolve the receiving device's local library
    /// UUID only when reading or writing the corresponding files.
    static func gameRules(for gameID: UUID? = nil) -> [Self] {
        let id = gameID?.uuidString ?? ""
        let cards = "GameSystems/" + id + "/pcsx2/memcards"
        return [
            Self(id: "game-ps2-card", title: "PS2 memory card", root: cards, path: [.extensionOf(["ps2", "mcd", "bin"])], singleFile: true),
            Self(id: "game-ps2-folder", title: "PS2 folder card", root: cards, path: [.name], singleFile: false),
            Self(id: "dc-vmu", title: "Dreamcast VMU", root: "MemoryCards/Dreamcast/" + id, path: [.extensionOf(["bin"])], singleFile: true),
        ]
    }

    static func location(_ slot: String, in rules: [Self] = rules) -> (rule: Self, relative: String)? {
        guard SyncedGame.safePath(slot) else { return nil }
        let parts = slot.components(separatedBy: "/")
        guard let rule = rules.first(where: { $0.id == parts[0] }), parts.count == rule.path.count + 1,
              zip(rule.path, parts.dropFirst()).allSatisfy({ $0.matches($1) }) else { return nil }
        return (rule, parts.dropFirst().joined(separator: "/"))
    }

    func enumerate(in support: URL, visit: (String, URL) throws -> Void) throws {
        let fm = FileManager.default
        func walk(_ folder: URL, depth: Int, relative: String) throws {
            try Task.checkCancellation()
            guard fm.fileExists(atPath: folder.path) else { return }
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
            guard try folder.resourceValues(forKeys: keys).isSymbolicLink != true else { throw SyncProblem("A console save folder is a symbolic link.") }
            let children = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            for child in children where path[depth].matches(child.lastPathComponent) {
                let suffix = relative + "/" + child.lastPathComponent
                let values = try child.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true, SyncedGame.safePath(suffix) else { throw SyncProblem("Invalid console save path.") }
                if depth + 1 == path.count {
                    if singleFile ? values.isRegularFile == true : values.isDirectory == true { try visit(suffix, child) }
                } else if values.isDirectory == true { try walk(child, depth: depth + 1, relative: suffix) }
            }
        }
        try walk(support.appendingPathComponent(root), depth: 0, relative: id)
    }
}
