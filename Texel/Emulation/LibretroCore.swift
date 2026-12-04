import Foundation

// The parts of the libretro ABI Texel uses, declared in Swift so no bridging header is needed.

struct RetroSystemAVInfo {
    var baseWidth: UInt32 = 0
    var baseHeight: UInt32 = 0
    var maxWidth: UInt32 = 0
    var maxHeight: UInt32 = 0
    var aspectRatio: Float = 0
    var fps: Double = 0
    var sampleRate: Double = 0
}

struct RetroGameInfo {
    var path: UnsafePointer<CChar>?
    var data: UnsafeRawPointer?
    var size: Int
    var meta: UnsafePointer<CChar>?
}

struct RetroVariable {
    var key: UnsafePointer<CChar>?
    var value: UnsafePointer<CChar>?
}

typealias RetroEnvironment = @convention(c) (UInt32, UnsafeMutableRawPointer?) -> Bool
typealias RetroVideoRefresh = @convention(c) (UnsafeRawPointer?, UInt32, UInt32, Int) -> Void
typealias RetroAudioSample = @convention(c) (Int16, Int16) -> Void
typealias RetroAudioSampleBatch = @convention(c) (UnsafePointer<Int16>?, Int) -> Int
typealias RetroInputPoll = @convention(c) () -> Void
typealias RetroInputState = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> Int16

enum RetroEnv {
    static let getCanDupe: UInt32 = 3
    static let getSystemDirectory: UInt32 = 9
    static let setPixelFormat: UInt32 = 10
    static let getVariable: UInt32 = 15
    static let getVariableUpdate: UInt32 = 17
    static let getSaveDirectory: UInt32 = 31
    static let setSystemAVInfo: UInt32 = 32
    static let setGeometry: UInt32 = 37
}

enum RetroPixelFormat: Int32 {
    case xrgb1555 = 0, xrgb8888 = 1, rgb565 = 2
}

/// Joypad button ids, in libretro's order. A mask bit is `1 << id`.
enum RetroPad: UInt32 {
    case b = 0, y, select, start, up, down, left, right, a, x, l, r, l2, r2, l3, r3

    var bit: UInt32 { 1 << rawValue }
}

enum LibretroError: LocalizedError {
    case missingCore(String)
    case missingSymbol(String)
    case loadFailed
    case guest(String)
    case hardwareContext(String)

    var errorDescription: String? {
        switch self {
        // Release builds leave out Play!, the PS2 core for players without a BIOS; ARMSX2 needs one.
        case .missingCore(let name) where name == LibretroCore.Kind.play.rawValue:
            String(localized: "PlayStation 2 games need a BIOS from your own PS2. Add it in Settings › System files.")
        case .missingCore(let name): String(format: "The %@ core isn't installed in this build.".localized, name)
        case .missingSymbol(let name): String(format: "The core is missing %@.".localized, name)
        case .loadFailed: "The core couldn't open this game.".localized
        case .guest(let message): message
        case .hardwareContext(let reason): String(format: "The graphics context couldn't be created. %@".localized, reason.localized)
        }
    }
}

/// One libretro core, loaded from its own embedded framework with dlopen.
/// Each core lives in a separate image, so several can ship side by side even though they export the same retro_* names.
final class LibretroCore {
    /// The cores this build ships. The raw value is the framework and binary name.
    enum Kind: String, CaseIterable {
        case mesen = "mesen_libretro"
        case mesens = "mesens_libretro"
        case clownmdemu = "clownmdemu_libretro"
        case pcsx = "pcsx_rearmed_libretro"
        case melonds = "melonds_libretro"
        case mupen = "mupen64plus_next_libretro"
        case flycast = "flycast_libretro"
        case mgba = "mgba_libretro"
        case vita = "texel_vita_libretro"
        case armsx2 = "armsx2_libretro"
        case ppsspp = "ppsspp_libretro"
        case play = "play_libretro"
        /// GameCube and Wii.
        case dolphin = "dolphin_libretro"
        /// Nintendo 3DS.
        case azahar = "azahar_libretro"

        /// PlayStation 2 has two cores. ARMSX2 is the more compatible one but needs a BIOS file from the
        /// player's own console in System/pcsx2/bios; Play! needs none, so it runs when there is no BIOS.
        static var playStation2: Kind {
            let fm = FileManager.default
            let bios = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("System/pcsx2/bios", isDirectory: true)
            let files = (try? fm.contentsOfDirectory(at: bios, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            return files.isEmpty ? .play : .armsx2
        }

        static func forSystem(_ system: GameSystem) -> Kind? {
            switch system {
            case .nes: .mesen
            case .snes: .mesens
            case .genesis: .clownmdemu
            case .ps1: .pcsx
            case .nds: .melonds
            // Dreamcast is held for version 1.1; Flycast is not embedded in 1.0 (see project.yml).
            case .dreamcast: nil
            case .n64: .mupen
            case .gba, .gb, .gbc: .mgba
            case .ps2: playStation2
            case .psp: .ppsspp
            case .vita: .vita
            case .gamecube, .wii: .dolphin
            case .n3ds: .azahar
            default: nil
            }
        }
    }

    let kind: Kind
    private let handle: UnsafeMutableRawPointer

    let setEnvironment: @convention(c) (RetroEnvironment) -> Void
    let setVideoRefresh: @convention(c) (RetroVideoRefresh) -> Void
    let setAudioSample: @convention(c) (RetroAudioSample) -> Void
    let setAudioSampleBatch: @convention(c) (RetroAudioSampleBatch) -> Void
    let setInputPoll: @convention(c) (RetroInputPoll) -> Void
    let setInputState: @convention(c) (RetroInputState) -> Void
    let initialize: @convention(c) () -> Void
    let deinitialize: @convention(c) () -> Void
    /// Takes a pointer to a `RetroGameInfo`.
    let loadGame: @convention(c) (UnsafeRawPointer?) -> Bool
    let unloadGame: @convention(c) () -> Void
    let pspSetDirectCheats: (@convention(c) (UnsafePointer<UInt32>?, Int) -> Bool)?
    let dolphinSetDirectCheats: (@convention(c) (UnsafePointer<UInt32>?, Int) -> Bool)?
    let threeDSGetScreenRects: (@convention(c) (UnsafeMutablePointer<Float>?, UInt32) -> UInt32)?
    let threeDSGetTitleID: (@convention(c) () -> UInt64)?
    let dolphinGetDiscID: (@convention(c) (UnsafeMutablePointer<CChar>, UnsafeMutablePointer<UInt16>) -> Bool)?
    let cheatReset: @convention(c) () -> Void
    let cheatSet: @convention(c) (UInt32, Bool, UnsafePointer<CChar>) -> Void
    let run: @convention(c) () -> Void
    let reset: @convention(c) () -> Void
    /// Takes a pointer to a `RetroSystemAVInfo`.
    let getSystemAVInfo: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let serializeSize: @convention(c) () -> Int
    let serialize: @convention(c) (UnsafeMutableRawPointer?, Int) -> Bool
    let unserialize: @convention(c) (UnsafeRawPointer?, Int) -> Bool
    let getMemoryData: @convention(c) (UInt32) -> UnsafeMutableRawPointer?
    let getMemorySize: @convention(c) (UInt32) -> Int
    // Play! only (Tools/play-interp/play.patch). Nil for every other core.
    /// Emulated vertical blanks since the core started. The core emulates on its own thread, so this is its speed.
    let setDreamcastRAMCheats: (@convention(c) (UnsafePointer<UInt32>?, UInt32) -> Void)?
    let vblankCount: (@convention(c) () -> UInt32)?
    let setPS2MetalLayer: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    let pausePS2Metal: (@convention(c) (Bool) -> Void)?
    let capturePS2Metal: (@convention(c) (UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Bool)?
    /// Port, then a device id from the core's own list. Only some cores need it called.
    let setControllerPortDevice: (@convention(c) (UInt32, UInt32) -> Void)?
    /// Why the game could not be booted, or nil.
    let bootError: (@convention(c) () -> UnsafePointer<CChar>?)?
    let setVitaSystemRoot: (@convention(c) (UnsafePointer<CChar>?) -> Void)?
    let setVitaSKUFlag: (@convention(c) (UInt32) -> Void)?
    /// The real length of the state the last `serialize` wrote.
    let stateSize: (@convention(c) () -> UInt64)?

    init(kind: Kind) throws {
        self.kind = kind
        let name = kind.rawValue
        let path = (Bundle.main.privateFrameworksPath ?? "") + "/\(name).framework/\(name)"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { throw LibretroError.missingCore(name) }
        self.handle = handle

        func symbol<T>(_ symbolName: String) throws -> T {
            guard let pointer = dlsym(handle, symbolName) else { throw LibretroError.missingSymbol(symbolName) }
            return unsafeBitCast(pointer, to: T.self)
        }
        setEnvironment = try symbol("retro_set_environment")
        setVideoRefresh = try symbol("retro_set_video_refresh")
        setAudioSample = try symbol("retro_set_audio_sample")
        setAudioSampleBatch = try symbol("retro_set_audio_sample_batch")
        setInputPoll = try symbol("retro_set_input_poll")
        setInputState = try symbol("retro_set_input_state")
        initialize = try symbol("retro_init")
        deinitialize = try symbol("retro_deinit")
        loadGame = try symbol("retro_load_game")
        unloadGame = try symbol("retro_unload_game")
        cheatReset = try symbol("retro_cheat_reset")
        cheatSet = try symbol("retro_cheat_set")
        run = try symbol("retro_run")
        reset = try symbol("retro_reset")
        getSystemAVInfo = try symbol("retro_get_system_av_info")
        serializeSize = try symbol("retro_serialize_size")
        serialize = try symbol("retro_serialize")
        unserialize = try symbol("retro_unserialize")
        getMemoryData = try symbol("retro_get_memory_data")
        getMemorySize = try symbol("retro_get_memory_size")
        func optional<T>(_ symbolName: String) -> T? {
            dlsym(handle, symbolName).map { unsafeBitCast($0, to: T.self) }
        }
        pspSetDirectCheats = optional("retro_texel_set_psp_cheats")
        dolphinSetDirectCheats = optional("texel_dolphin_set_direct_cheats")
        threeDSGetScreenRects = optional("retro_texel_get_3ds_screen_rects")
        threeDSGetTitleID = optional("retro_texel_get_3ds_title_id")
        dolphinGetDiscID = optional("texel_dolphin_get_disc_id")
        setDreamcastRAMCheats = optional("retro_texel_set_dreamcast_ram_cheats")
        vblankCount = optional("texel_play_vblank_count")
        setPS2MetalLayer = optional("texel_ps2_set_direct_layer")
        pausePS2Metal = optional("texel_ps2_pause_direct")
        capturePS2Metal = optional("texel_ps2_direct_thumbnail")
        setControllerPortDevice = dlsym(handle, "retro_set_controller_port_device").map {
            unsafeBitCast($0, to: (@convention(c) (UInt32, UInt32) -> Void).self)
        }
        bootError = optional(kind == .vita ? "texel_vita_boot_error" : "texel_play_boot_error")
        setVitaSystemRoot = optional("texel_vita_set_system_root")
        setVitaSKUFlag = optional("texel_vita_set_sku_flag")
        stateSize = optional("texel_play_state_size")
    }

    #if DEBUG
    /// Screenshot mode: the still-picture player (`StillCore`) behind the interface of a real core.
    init(stillPictureAs kind: Kind) throws {
        self.kind = kind
        guard let handle = dlopen(nil, RTLD_NOW) else { throw LibretroError.loadFailed }
        self.handle = handle
        setEnvironment = StillCore.setEnvironment
        setVideoRefresh = StillCore.setVideoRefresh
        setAudioSample = StillCore.setAudioSample
        setAudioSampleBatch = StillCore.setAudioSampleBatch
        setInputPoll = StillCore.setInputPoll
        setInputState = StillCore.setInputState
        initialize = StillCore.nothing
        deinitialize = StillCore.nothing
        loadGame = StillCore.loadGame
        unloadGame = StillCore.unloadGame
        cheatReset = StillCore.nothing
        cheatSet = StillCore.cheatSet
        run = StillCore.run
        reset = StillCore.reset
        getSystemAVInfo = StillCore.getSystemAVInfo
        serializeSize = StillCore.serializeSize
        serialize = StillCore.serialize
        unserialize = StillCore.unserialize
        getMemoryData = StillCore.getMemoryData
        getMemorySize = StillCore.getMemorySize
        pspSetDirectCheats = nil
        dolphinSetDirectCheats = nil
        threeDSGetScreenRects = nil
        threeDSGetTitleID = nil
        dolphinGetDiscID = nil
        setDreamcastRAMCheats = nil
        vblankCount = nil
        setPS2MetalLayer = nil
        pausePS2Metal = nil
        capturePS2Metal = nil
        setControllerPortDevice = nil
        bootError = nil
        setVitaSystemRoot = nil
        setVitaSKUFlag = nil
        stateSize = nil
    }
    #endif

    deinit {
        dlclose(handle)
    }
}
