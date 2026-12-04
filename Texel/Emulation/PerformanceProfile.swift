import Foundation

/// How a game trades picture sharpness for speed, on the consoles whose core renders at a choice of internal
/// resolutions. The player picks a default in Settings and can override it per game in Game settings.
///
/// Balanced is what Texel did before profiles existed: it sets nothing, so every core keeps the values in
/// `LibretroCore.Kind.optionDefaults` (or its own default). A resolution the player chose for one game in
/// Game settings always wins over the profile's.
enum PerformanceProfile: String, Codable, CaseIterable, Identifiable {
    case quality, balanced, performance

    var id: Self { self }

    /// Where Settings keeps the default profile for every game.
    static let preferenceKey = "performanceProfile"

    static func global(_ defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init) ?? .balanced
    }

    var title: String {
        switch self {
        case .quality: "Quality"
        case .balanced: "Balanced"
        case .performance: "Performance"
        }
    }

    /// One line under the choice so the trade is clear.
    var summary: String {
        switch self {
        case .quality: "Sharper picture, one step up in internal resolution. Needs a recent iPhone and runs warmer."
        case .balanced: "Texel's usual settings for each console."
        case .performance: "Lowest internal resolution, sharpened with MetalFX where it can. Smoothest and coolest-running."
        }
    }

    /// Consoles where the profile changes something: those with an internal-resolution choice, and the Switch.
    static func supports(_ system: GameSystem) -> Bool {
        (system == .nintendoSwitch && SwitchCore.engineReadsTexelSettings) || GamePreferences.resolutions(for: system) != nil
    }

    /// Switch: the engine's render scale of the console's 720p handheld picture (`TEXEL_SWITCH_RES_SCALE`, MeloNX
    /// patch 0015). Balanced keeps 1x. Performance renders at 540p; Quality at 1080p, the docked console's size.
    var switchRenderScale: String {
        switch self {
        case .performance: "0.75"
        case .balanced: "1"
        case .quality: "1.5"
        }
    }

    /// One core's internal-resolution option and the value Performance and Quality pick. Balanced is not listed:
    /// it keeps the core's usual value.
    struct ResolutionSteps: Equatable {
        let key: String
        let performance: String
        let quality: String
    }

    /// The whole per-console mapping. Performance is always the console's native (lowest) resolution; Quality is one
    /// step above Balanced. No core hacks: only the resolution changes, plus MetalFX (see `metalFX(for:)`).
    static func resolutionSteps(for kind: LibretroCore.Kind) -> ResolutionSteps? {
        switch kind {
        // GameCube/Wii: Balanced is already native (1x, 640x528). Quality renders at 2x (1280x1056).
        case .dolphin: ResolutionSteps(key: "dolphin_efb_scale", performance: "1", quality: "2")
        // 3DS: Balanced is already native (1x, 400x240). Quality renders at 2x (800x480).
        case .azahar: ResolutionSteps(key: "citra_resolution_factor", performance: "1", quality: "2")
        // PS2 with a BIOS (ARMSX2): Balanced is the core's native 1x. Quality renders at 2x.
        case .armsx2: ResolutionSteps(key: "armsx2_upscale", performance: "1x", quality: "2x")
        // PS2 without a BIOS (Play!): Balanced is 1x. Quality is 2x; its frames are read back, so 2x costs more here.
        case .play: ResolutionSteps(key: "play_res_multi", performance: "1x", quality: "2x")
        // PSP: Balanced is Texel's 2x (960x544). Performance drops to native 480x272, Quality goes to 3x (1440x816).
        case .ppsspp: ResolutionSteps(key: "ppsspp_internal_resolution", performance: "480x272", quality: "1440x816")
        // Nintendo 64 (GLideN64): Balanced is already the lowest, 320x240. Quality renders at 640x480.
        case .mupen: ResolutionSteps(key: "mupen64plus-43screensize", performance: "320x240", quality: "640x480")
        // Dreamcast (not shipped in 1.0): Balanced is native 640x480. Quality renders at 1280x960.
        case .flycast: ResolutionSteps(key: "reicast_internal_resolution", performance: "640x480", quality: "1280x960")
        default: nil
        }
    }

    /// Core options this profile sets on top of the core's defaults. Balanced sets none.
    func coreOptions(for kind: LibretroCore.Kind) -> [String: String] {
        guard self != .balanced, let steps = Self.resolutionSteps(for: kind) else { return [:] }
        return [steps.key: self == .quality ? steps.quality : steps.performance]
    }

    /// Whether MetalFX upscaling is on when the game has no choice of its own. Performance turns it on so a native
    /// picture still looks sharp on the phone's screen; it only works on the Vulkan-rendered consoles.
    func metalFX(for system: GameSystem) -> Bool {
        self == .performance && GamePreferences.supportsMetalFX(system)
    }
}
