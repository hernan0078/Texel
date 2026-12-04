import Foundation

/// A retro look drawn over the game picture: the pixel grid of a handheld's LCD, or the scanlines, mask and curve of
/// a tube TV. Only for consoles whose frames Texel draws itself (`supports`); the shaders are in ScreenEffects.metal.
/// Software-rendered frames are drawn by ScreenEffectLayer.swift; the PSP's Vulkan frames by the hardware presenter
/// (HardwareRender/TexelScreenEffectHW.m).
///
/// The player picks a default in Settings for handhelds and one for TV consoles, and can override it per game.
enum ScreenEffect: String, Codable, CaseIterable, Identifiable {
    case none, lcd, crt, scanlines

    var id: Self { self }

    var title: String {
        switch self {
        case .none: "No effect"
        case .lcd: "LCD grid"
        case .crt: "CRT"
        case .scanlines: "Scanlines"
        }
    }

    /// One line under the choice.
    var summary: String {
        switch self {
        case .none: "The game's pixels as they are."
        case .lcd: "The fine grid between the pixels of a handheld's screen."
        case .crt: "A tube TV: scanlines, a colour mask, a soft glow and a slight curve."
        case .scanlines: "Flat scanlines and a light mask. The lightest on the battery."
        }
    }

    /// The consoles whose frames go through Texel's own presentation, early enough that the effect suits them.
    /// The PSP renders with Vulkan, but its presenter draws the effect too. Later consoles (PS2, GameCube, Wii,
    /// Wii U, 3DS, Vita, Switch) aren't offered it.
    static func supports(_ system: GameSystem) -> Bool { handhelds.contains(system) || tvConsoles.contains(system) }

    static let handhelds: Set<GameSystem> = [.gb, .gbc, .gba, .nds, .psp]
    static let tvConsoles: Set<GameSystem> = [.nes, .snes, .genesis, .n64, .ps1]

    /// Where Settings keeps the default for each group of consoles.
    static let handheldPreferenceKey = "screenEffect.handheld"
    static let tvPreferenceKey = "screenEffect.tv"

    static func preferenceKey(for system: GameSystem) -> String? {
        if handhelds.contains(system) { return handheldPreferenceKey }
        if tvConsoles.contains(system) { return tvPreferenceKey }
        return nil
    }

    /// Settings' default for this console's group; None until the player picks one.
    static func global(for system: GameSystem, _ defaults: UserDefaults = .standard) -> Self {
        guard let key = preferenceKey(for: system) else { return .none }
        return defaults.string(forKey: key).flatMap(Self.init) ?? .none
    }

    /// Shader settings for one console, packed as the fourth vector of `ScreenEffectUniforms`.
    /// LCD grid: x is how dark the lines between pixels are, y darkens mid-tones like the unlit screens of the
    /// Game Boy family (games were drawn for them; DS and PSP screens are lit). CRT: x is the brightness boost.
    func parameters(for system: GameSystem) -> SIMD4<Float> {
        switch self {
        case .lcd: SIMD4(18, [.gb, .gbc, .gba].contains(system) ? 1 : 0, 0, 0)
        case .crt: SIMD4(1.25, 0, 0, 0)
        case .scanlines, .none: .zero
        }
    }

    /// The code `texel_hw_set_screen_effect` takes.
    var hardwareCode: Int32 {
        switch self {
        case .none: 0
        case .lcd: 1
        case .crt: 2
        case .scanlines: 3
        }
    }
}

extension GamePreferences {
    /// The effect this game is drawn with: its own choice, else Settings' default for its kind of console.
    func screenEffect(for system: GameSystem, defaults: UserDefaults = .standard) -> ScreenEffect {
        guard ScreenEffect.supports(system) else { return .none }
        return screenEffect ?? ScreenEffect.global(for: system, defaults)
    }
}

/// Watches a game's speed while a screen effect is on, so the player can be offered to turn the effect off when the
/// game can't keep full speed. Fed once a second with the frames the core produced (`EmulatorSession.measuredFPS`).
/// The first seconds after starting are skipped (loading runs slow on its own), and so is any second the watch is
/// told not to count (no effect, paused, fast-forward), which also starts the count again.
struct ScreenEffectSpeedWatch: Equatable {
    /// Below this share of full speed a second counts as slow.
    static let slowShare = 0.9
    /// Slow seconds in a row before the notice.
    static let slowSeconds = 8
    /// Seconds of play skipped after the game starts.
    static let warmUpSeconds = 10

    private(set) var playedSeconds = 0
    private(set) var slowInARow = 0

    /// Records one second. True on the second that completes a slow run (the notice is due).
    mutating func record(framesPerSecond measured: Double, fullSpeed: Double, counting: Bool) -> Bool {
        guard counting, fullSpeed > 0 else { slowInARow = 0; return false }
        playedSeconds += 1
        guard playedSeconds > Self.warmUpSeconds else { return false }
        if measured < fullSpeed * Self.slowShare { slowInARow += 1 } else { slowInARow = 0 }
        return slowInARow == Self.slowSeconds
    }
}
