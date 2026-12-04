import Foundation

/// The Wii U core: MuffinEMU's Cemu-based core and its plain-C bridge (both MPL-2.0), built by
/// `Tools/build_core_wiiu.sh` into `Cemu.framework`. Like the libretro cores it is embedded without being
/// linked and opened with dlopen, so the functions of `CemuBridge.h` that Texel uses are declared here.
///
/// The core can be initialised once per process, so there is one shared instance and it is never closed.
final class CemuCore {
    /// `CemuBridgeButton` in CemuBridge.h. The values are part of the bridge's ABI.
    enum Button: Int32 {
        case a = 1, b, x, y, l, r, zl, zr, plus, minus, up, down, left, right, stickL, stickR, home
    }

    /// `CemuBridgeStick`.
    enum Stick: Int32 {
        case left = 0, right
    }

    /// `cemu_bridge_cpu_mode()`.
    enum CPUMode: Int32 {
        case undecided = 0, interpreter, recompiler
    }

    enum LoadError: LocalizedError {
        case missingCore
        case missingSymbol(String)

        var errorDescription: String? {
            switch self {
            case .missingCore: "The Wii U core isn't installed in this build.".localized
            case .missingSymbol(let name): String(format: "The Wii U core is missing %@.".localized, name)
            }
        }
    }

    static let frameworkName = "Cemu"

    /// True when this build carries the core.
    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: binaryPath)
    }

    private static var binaryPath: String {
        (Bundle.main.privateFrameworksPath ?? "") + "/\(frameworkName).framework/\(frameworkName)"
    }

    private static var loaded: Result<CemuCore, Error>?

    /// Opens the core the first time it is asked for. Main thread only.
    static func shared() throws -> CemuCore {
        if let loaded { return try loaded.get() }
        let result = Result { try CemuCore() }
        loaded = result
        return try result.get()
    }

    typealias CString = UnsafePointer<CChar>

    let initialize: @convention(c) (CString?) -> Void
    /// Returns a `CemuBridgeStatus`; 0 means the title started.
    let bootTitle: @convention(c) (CString?) -> Int32
    /// Takes a `UIView *` whose layer is a `CAMetalLayer`, its size in points and its scale.
    let registerRenderSurface: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32, Double) -> Void
    let resizeRenderSurface: @convention(c) (Int32, Int32, Double, Bool) -> Void
    let setRecompilerEnabled: @convention(c) (Bool) -> Void
    let setGraphicsAPI: @convention(c) (Int32) -> Void
    let cpuMode: @convention(c) () -> Int32
    let cpuModeDetail: @convention(c) () -> CString?
    let statusText: @convention(c) () -> CString?
    let framesPerSecond: @convention(c) () -> Double
    let isTitleRunning: @convention(c) () -> Bool
    let pause: @convention(c) () -> Void
    let resume: @convention(c) () -> Void
    let shutdownTitle: @convention(c) () -> Void
    let cleanStartRequired: @convention(c) () -> Bool
    let setButtonState: @convention(c) (Int32, Bool) -> Void
    let setStickAxis: @convention(c) (Int32, Float, Float) -> Void
    let releaseAllButtons: @convention(c) () -> Void
    let refreshInputDevices: @convention(c) () -> Void
    let setGamePadController: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let setProController: @convention(c) (UInt32, UnsafeMutableRawPointer?) -> Void
    let setProControllersPaused: @convention(c) (Bool) -> Void
    let pollControllers: @convention(c) () -> Void
    /// Hands a physical controller to the app's menu (true) or back to the game (false).
    let setMenuCapture: @convention(c) (Bool) -> Void
    /// Same-session save states: the file only loads into the launch that wrote it. No Texel UI uses these yet.
    let saveState: @convention(c) (CString?) -> Bool
    let loadState: @convention(c) (CString?) -> Bool
    let saveStateLastError: @convention(c) () -> CString?
    /// Which Wii U screen the main surface shows: true for the GamePad screen, false for the TV. The second
    /// argument is for a separate GamePad surface, which Texel doesn't register.
    let setTVVolume: @convention(c) (Int32) -> Void
    let setPadVolume: @convention(c) (Int32) -> Void
    let setOutputSources: @convention(c) (Bool, Bool) -> Void
    /// The GamePad's own screen on a second surface, its visibility, and its touchscreen. Optional: an older
    /// core without them shows the TV picture only.
    let registerPadRenderSurface: (@convention(c) (UnsafeMutableRawPointer?, Int32, Int32, Double) -> Void)?
    let releasePadRenderSurface: (@convention(c) () -> Void)?
    let setVisibleOutputs: (@convention(c) (Bool, Bool) -> Void)?
    let ensurePadLayer: (@convention(c) () -> Void)?
    /// Touch on the GamePad screen, in that surface's physical pixels.
    let setPadTouch: (@convention(c) (Double, Double, Bool) -> Void)?
    var supportsGamePadScreen: Bool { registerPadRenderSurface != nil && releasePadRenderSurface != nil }
    /// Cemu's own on-screen text (controller profile, shader compiling, friends, battery, and the overlay's
    /// fps/CPU/RAM/debug lines). Texel turns all of it off; it is desktop debugging text, not player UI.
    private let notificationSwitches: [@convention(c) (Bool) -> Void]

    func hideCoreOnScreenText() {
        for setter in notificationSwitches { setter(false) }
    }

    /// Sets the console language games read when they ask the system (Cemu's `console_language`, a
    /// CafeConsoleLanguage number). The core has no C bridge call for it, so this goes through its Objective-C
    /// settings class, which also saves config.xml. Call after `initialize`, which loads that file over any earlier value.
    func setConsoleLanguage(_ value: Int) {
        guard let type = NSClassFromString("CemuConfigWrapper") as? NSObject.Type,
              type.responds(to: NSSelectorFromString("shared")),
              let shared = type.perform(NSSelectorFromString("shared"))?.takeUnretainedValue() as? NSObject,
              shared.responds(to: NSSelectorFromString("setConsoleLanguage:")) else {
            NSLog("texel-wiiu this core can't set the console language")
            return
        }
        shared.setValue(NSNumber(value: value), forKey: "consoleLanguage")
    }

    private init() throws {
        guard let handle = dlopen(Self.binaryPath, RTLD_NOW | RTLD_LOCAL) else { throw LoadError.missingCore }

        func symbol<T>(_ name: String) throws -> T {
            guard let pointer = dlsym(handle, name) else { throw LoadError.missingSymbol(name) }
            return unsafeBitCast(pointer, to: T.self)
        }
        initialize = try symbol("cemu_bridge_initialize")
        bootTitle = try symbol("cemu_bridge_boot_title")
        registerRenderSurface = try symbol("cemu_bridge_register_render_surface")
        resizeRenderSurface = try symbol("cemu_bridge_resize_render_surface")
        setRecompilerEnabled = try symbol("cemu_bridge_set_recompiler_enabled")
        setGraphicsAPI = try symbol("cemu_bridge_set_graphics_api")
        cpuMode = try symbol("cemu_bridge_cpu_mode")
        cpuModeDetail = try symbol("cemu_bridge_cpu_mode_detail")
        statusText = try symbol("cemu_bridge_status_text")
        framesPerSecond = try symbol("cemu_bridge_get_fps")
        isTitleRunning = try symbol("cemu_bridge_is_title_running")
        pause = try symbol("cemu_bridge_pause")
        resume = try symbol("cemu_bridge_resume")
        shutdownTitle = try symbol("cemu_bridge_shutdown_title")
        cleanStartRequired = try symbol("cemu_bridge_clean_start_required")
        setButtonState = try symbol("cemu_bridge_set_button_state")
        setStickAxis = try symbol("cemu_bridge_set_stick_axis")
        releaseAllButtons = try symbol("cemu_bridge_release_all_buttons")
        refreshInputDevices = try symbol("cemu_bridge_refresh_input_devices")
        setGamePadController = try symbol("cemu_bridge_set_gamepad_controller")
        setProController = try symbol("cemu_bridge_set_pro_controller")
        setProControllersPaused = try symbol("cemu_bridge_set_pro_controllers_paused")
        pollControllers = try symbol("cemu_bridge_poll_controllers")
        setMenuCapture = try symbol("cemu_bridge_set_menu_capture")
        saveState = try symbol("cemu_bridge_save_state")
        loadState = try symbol("cemu_bridge_load_state")
        saveStateLastError = try symbol("cemu_bridge_save_state_last_error")
        setTVVolume = try symbol("cemu_bridge_set_tv_volume")
        setPadVolume = try symbol("cemu_bridge_set_pad_volume")
        setOutputSources = try symbol("cemu_bridge_set_output_sources")
        func optional<T>(_ name: String) -> T? { dlsym(handle, name).map { unsafeBitCast($0, to: T.self) } }
        registerPadRenderSurface = optional("cemu_bridge_register_pad_render_surface")
        releasePadRenderSurface = optional("cemu_bridge_release_pad_render_surface")
        setVisibleOutputs = optional("cemu_bridge_set_visible_outputs")
        ensurePadLayer = optional("cemu_bridge_ensure_pad_layer")
        setPadTouch = optional("cemu_bridge_set_pad_touch")
        // Optional: an older core without one of these keeps that text.
        let notifications = ["controller_profiles", "controller_battery", "shader_compiling", "friends"]
            .map { "cemu_bridge_set_notification_\($0)" }
        let overlay = ["fps", "cpu_mode", "cpu_usage", "cpu_per_core_usage", "ram_usage", "vram_usage", "drawcalls", "debug"]
            .map { "cemu_bridge_set_overlay_\($0)" }
        notificationSwitches = (notifications + overlay).compactMap { (name: String) -> (@convention(c) (Bool) -> Void)? in
            dlsym(handle, name).map { unsafeBitCast($0, to: (@convention(c) (Bool) -> Void).self) }
        }
    }

    var status: String {
        statusText().map { String(cString: $0) } ?? ""
    }

    /// What a `CemuBridgeStatus` other than 0 means, in words for the player.
    static func describe(bootStatus: Int32) -> String {
        switch bootStatus {
        case 1: "This file isn't a Wii U program the core can run."
        case 2: "The core couldn't open this game's files."
        case 3: "This disc image is encrypted and no key for it was found."
        case 4, 8, 9: "This game is encrypted and its ticket or key is missing."
        case 5: "This file isn't a Wii U game."
        case 6: "This is an update or add-on. Its base game isn't installed."
        case 7, 10: "This game's files are incomplete."
        default: String(format: "The Wii U core couldn't start this game (status %d).".localized, bootStatus)
        }
    }
}
