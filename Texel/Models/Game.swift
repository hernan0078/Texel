import Foundation

struct Game: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var system: GameSystem
    /// Folder name inside the Games directory. Each game owns one folder so multi-file discs stay together.
    var folder: String
    /// The file a core should open (a .cue for disc images with tracks, otherwise the ROM itself).
    var fileName: String
    var sizeBytes: Int64
    var addedAt = Date()
    var lastPlayedAt: Date?
    var isFavorite = false
    /// The imported file's name without extension, used to match cover art.
    var originalName: String?
    /// Distinguishes an intentional second library entry with identical ROM bytes and separate saves.
    var syncCopyID: UUID?
    /// Set when a cover image exists on disk for this game.
    var coverUpdatedAt: Date?
    /// True for placeholder entries created by the `-seedDemoLibrary` launch argument.
    var isDemo = false

    /// The WebAssembly build of Play! for PS2 disc images without a BIOS. Off: on iOS 27 WebKit rejects its module
    /// ("WebAssembly.Module doesn't validate", 28 Nov 2026, iPhone 18 Pro), leaving a black screen. Without a BIOS,
    /// discs run on the native Play! core instead. `-ps2WebCore YES` turns it back on for testing a fixed build.
    var usesWebPS2Core: Bool {
        guard system == .ps2, ["iso", "bin"].contains((fileName as NSString).pathExtension.lowercased()) else { return false }
        guard UserDefaults.standard.bool(forKey: "ps2WebCore") else { return false }
        // Release builds don't carry the web core (playjs).
        guard Bundle.main.url(forResource: "playjs", withExtension: nil) != nil else { return false }
        return LibretroCore.Kind.playStation2 == .play
    }

    /// The game can rewind, keep save states and run fast. The Switch, Wii U and web PS2 players can't, so only the
    /// Touch controls and Game menu shortcuts work in them.
    var supportsStateShortcuts: Bool {
        system != .nintendoSwitch && system != .wiiu && !usesWebPS2Core
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}
