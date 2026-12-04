import Foundation

/// Higher internal resolution is part of Texel Pro on the consoles where it costs the most: PS2, 3DS, PSP,
/// GameCube and Wii. Every player keeps each console's normal resolution (its Balanced value). Players who had Texel
/// before 1.0.5 keep the higher resolutions free: it was free when they started using it.
enum HighResolution {
    static let legacyKey = "pro.legacyHighResolution"
    static let consoles: Set<GameSystem> = [.ps2, .n3ds, .psp, .gamecube, .wii]

    /// Decided once, on the first launch of a version with this gate: an install that already had games, or had
    /// already seen What's New, is an existing player. Must run before What's New records the version.
    static func markExistingInstall(hasGames: Bool, defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: legacyKey) == nil else { return }
        let existing = hasGames || defaults.string(forKey: "whatsNew.lastShownVersion") != nil
        defaults.set(existing, forKey: legacyKey)
    }

    /// Whether this player may use resolutions above the normal one.
    static func allowed(isPro: Bool = ProStore.entitled, defaults: UserDefaults = .standard) -> Bool {
        isPro || defaults.bool(forKey: legacyKey)
    }

    /// Whether a per-game resolution choice is free: any choice on other consoles, and up to the console's
    /// normal resolution here (PSP's normal is 2×, 960x544; the others are native).
    static func isFree(_ value: String, system: GameSystem) -> Bool {
        guard consoles.contains(system), let values = GamePreferences.resolutions(for: system)?.values,
              let index = values.firstIndex(of: value) else { return true }
        return index <= (system == .psp ? 1 : 0)
    }

    /// Whether a performance profile is free on this console. Quality raises the resolution.
    static func isFree(_ profile: PerformanceProfile, system: GameSystem) -> Bool {
        profile != .quality || !consoles.contains(system)
    }
}
