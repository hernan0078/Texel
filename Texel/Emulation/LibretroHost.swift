import Foundation
import GameController
import QuartzCore
import UIKit

private final class PS2MetalLayer: CAMetalLayer {
    static let output = CGSize(width: 640, height: 480)
    static func outputSize(for pixels: CGSize) -> CGSize {
        let scale = min(1, 640 / max(1, max(pixels.width, pixels.height)))
        return CGSize(width: max(1, (pixels.width * scale).rounded()), height: max(1, (pixels.height * scale).rounded()))
    }
}

// The frontend services newer cores expect beyond pixels, sound and buttons: core options, a log,
// and a GPU context. The C half (variadic logging, Vulkan) is in HardwareRender/TexelHardwareRender.c.

extension RetroEnv {
    static let setVariables: UInt32 = 16
    static let setSupportNoGame: UInt32 = 18
    static let getCoreOptionsVersion: UInt32 = 52
    static let setCoreOptionsV2: UInt32 = 67
    static let setCoreOptionsV2Intl: UInt32 = 68
}

/// libretro device ids and the joypad id that asks for every button at once.
enum RetroDevice {
    static let joypad: UInt32 = 1
    static let analog: UInt32 = 5
    static let pointer: UInt32 = 6
    static let joypadMask: UInt32 = 256
}

extension LibretroCore.Kind {
    /// Cores that draw with the GPU and hand over a finished image instead of a pixel buffer.
    var usesHardwareRender: Bool { self == .armsx2 || self == .ppsspp || self == .dolphin || self == .azahar }

    /// Cores that open the game file themselves. Their content is too large to load into memory first.
    var needsFullPath: Bool { self == .flycast || self == .vita || self == .mesen || self == .clownmdemu || self == .pcsx || self == .armsx2 || self == .ppsspp || self == .play || self == .dolphin || self == .azahar }

    /// Cores whose console has a touch screen inside the game picture: touches on the picture reach the
    /// core as the libretro pointer device.
    var usesPointer: Bool { self == .melonds || self == .azahar || self == .dolphin || self == .vita }

    /// Where the core centres its pointer on the picture and how far half its range reaches. Measured for
    /// Dolphin on Super Mario Galaxy's file select: with the sensor bar "below the TV" the centre sits low
    /// (76% down). Half the range reaches 0.66 of the width, and 0.87 of the height once the
    /// vertical field is widened to 35 degrees so the top edge can be reached.
    var pointerCalibration: (centerX: Float, centerY: Float, halfWidth: Float, halfHeight: Float) {
        self == .dolphin ? (0.5, 0.76, 0.66, 0.87) : (0.5, 0.5, 0.5, 0.5)
    }

    /// Cores whose picture is not square-pixelled: the frame is shown at the aspect ratio the core
    /// reports (4:3 or 16:9 for a 640 x 528 Wii frame) instead of at its pixel size.
    var usesReportedAspect: Bool { [.flycast, .dolphin, .mesen, .mesens, .pcsx, .clownmdemu, .mupen].contains(self) }

    /// The device to plug into port 1 with `retro_set_controller_port_device`, for cores that start with
    /// nothing connected. Nil leaves the core's own default.
    func controllerDevice(for system: GameSystem) -> UInt32? {
        if self == .flycast || self == .armsx2 { return RetroDevice.joypad }
        if self == .pcsx { return (2 << 8) | RetroDevice.analog } // PCSX DualShock
        guard self == .dolphin else { return nil }
        // Dolphin's ids: 1 is a GameCube pad, (3 << 8) | 1 a Wii Remote with a Nunchuk. With the Nunchuk
        // the core maps: left stick = Nunchuk stick, right stick = pointer, A = A, B = B, X = C, Y = Z,
        // d-pad = d-pad, L = minus, R = plus, Start = 1, Select = 2, R2 = shake Remote, L2 = shake Nunchuk.
        return system == .wii ? (3 << 8) | 1 : 1
    }

    /// Environment variables to set before the core creates its Vulkan instance.
    var driverEnvironment: [String: String] {
        // Dolphin rewrites descriptor sets for every draw, which MoltenVK makes very slow with Metal argument buffers.
        self == .dolphin ? ["MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS": "0"] : [:]
    }

    /// A folder of support files the core expects inside the system directory, shipped in the app bundle.
    var bundledAssets: (resource: String, folder: String)? {
        switch self {
        case .ppsspp: ("ppsspp_assets", "PPSSPP")
        // Holds "Sys": per-game settings, fonts and the Wii system data.
        case .dolphin: ("dolphin_assets", "dolphin-emu")
        default: nil
        }
    }

    /// Option values Texel sets unless the player has chosen otherwise.
    var optionDefaults: [String: String] {
        switch self {
        case .flycast:
            return ["reicast_internal_resolution": "640x480", "reicast_device_port1_slot1": "VMU",
                    "reicast_per_content_vmus": "All VMUs"]
        case .pcsx:
            return ["pcsx_rearmed_bios": "auto"]
        case .melonds:
            return ["melonds_console_mode": "DS", "melonds_touch_mode": "Touch",
                    "melonds_screen_layout": "Top/Bottom", "melonds_use_fw_settings": "disabled"]
        case .mupen:
            return ["mupen64plus-cpucore": "cached_interpreter", "mupen64plus-rsp-plugin": "hle",
                    "mupen64plus-rdp-plugin": "gliden64", "mupen64plus-ThreadedRenderer": "False",
                    "mupen64plus-43screensize": "320x240", "mupen64plus-alt-map": "True"]
        case .armsx2:
            // Use the same PS2 machine on the device and in simulator picture checks.
            return ["armsx2_renderer": "Vulkan", "armsx2_cpu_mode": "Interpreter", "armsx2_mtvu": "enabled",
                    "armsx2_fast_boot": "enabled", "armsx2_instant_vu1": "enabled",
                    "armsx2_ee_fpu": "Native", "armsx2_gs_queue_mode": "Park", "armsx2_speedups": "Auto"]
        case .ppsspp:
            // "IR JIT" is the core's name for its IR interpreter, which maps no executable memory. It is the
            // mode an App Store build has to use, so it is the default everywhere and what gets measured.
            return [
                "ppsspp_cpu_core": "IR JIT", "ppsspp_backend": "vulkan", "ppsspp_internal_resolution": "960x544",
                "ppsspp_fast_memory": "enabled", "ppsspp_frameskip": "Off",
            ]
        case .dolphin:
            // No recompiler and no executable memory: "5" is the Cached Interpreter, fastmem needs a fault
            // handler and a huge reservation, and DSP HLE avoids the DSP recompiler.
            return [
                "dolphin_cpu_core": "5", "dolphin_fastmem": "disabled", "dolphin_fastmem_arena": "disabled",
                "dolphin_dsp_hle": "enabled", "dolphin_dsp_jit": "disabled", "dolphin_renderer": "Hardware",
                "dolphin_efb_scale": "1", "dolphin_osd_enabled": "disabled",
                // CPU and GPU emulation on one thread. An iPhone has two fast cores, and two emulation threads
                // kept in step spent much of their time waiting on each other; unsynchronised they lost sync.
                "dolphin_main_cpu_thread": "disabled",
                // The Wii pointer follows the libretro pointer device ("2"): a finger on the picture, or the
                // controller's right stick, which Texel turns into the same thing. The core's own stick mode
                // hides the cursor whenever the stick rests.
                // Reading pixels back from the GPU for the game's CPU is very slow on iPhone graphics: turning
                // it off took Super Mario Galaxy gameplay from 23 to 32 fps. A few games use it for aiming.
                "dolphin_efb_access_enable": "disabled",
                "dolphin_ir_mode": "2",
                "dolphin_ir_pitch": "35",
            ]
        case .play:
            // Native resolution: the interpreter leaves little time to spare, and frames are read back.
            return ["play_res_multi": "1x", "play_presentation_mode": "Fit Screen", "play_bilinear_filtering": "false"]
        case .azahar:
            // The core is built without any code generator (no Dynarmic, no shader JIT), so there is no JIT
            // option to turn off: the choice is between its two interpreters. Vulkan runs on MoltenVK.
            // The disk shader cache is on: compiled shaders are kept in the core's system folder, so a game only
            // stutters the first time it meets a shader (patch 0011 also compiles new ones off the frame).
            // The simulator's Metal driver has no texture buffers, which the Vulkan renderer needs for its
            // lookup tables (it aborts in MoltenVK's MVKBufferView::getMTLTexture), so the simulator uses the
            // core's software renderer.
            #if targetEnvironment(simulator)
            let renderer = "Software"
            #else
            let renderer = "Vulkan"
            #endif
            return [
                "citra_use_fastinterp": "enabled", "citra_graphics_api": renderer, "citra_resolution_factor": "1",
                "citra_layout_option": "default", "citra_large_screen_proportion": "2.00", "citra_use_disk_shader_cache": "enabled",
                // The right stick is the New 3DS C-stick only. Azahar's default also moves a touch cursor with it
                // (R3 taps), which a phone doesn't need: fingers touch the bottom screen directly.
                "citra_analog_function": "c_stick",
            ]
        default:
            return [:]
        }
    }

    /// Shrinks a save state to the bytes that matter. ARMSX2 reports a fixed 68 MB buffer and writes the
    /// real length in the first eight bytes; the core accepts the shortened block back.
    func compactState(_ state: Data) -> Data {
        guard self == .armsx2, state.count > 8 else { return state }
        let length = state.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        guard length > 0, length <= UInt64(state.count - 8) else { return state }
        return state.prefix(8 + Int(length))
    }
}

/// libretro retains the directory pointer across calls. Keep its UTF-8 storage alive for the session.
final class CoreSaveDirectory {
    let path: UnsafeMutablePointer<CChar>

    init(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let storage = strdup(directory.path) else { throw CocoaError(.fileWriteOutOfSpace) }
        path = storage
    }

    deinit { free(path) }
}

/// The options one core declared, and the value each currently has.
final class CoreOptions {
    private let layoutLock = NSLock()
    private var threeDSLayout: String?
    private var layoutChanged = false
    private var swingEnabled: Bool?

    func setSwing(_ value: Bool) {
        layoutLock.withLock { swingEnabled = value; layoutChanged = true }
    }

    func setThreeDSLayout(_ value: String) {
        layoutLock.withLock {
            if threeDSLayout != value { threeDSLayout = value; layoutChanged = true }
        }
    }

    func consumeLayoutChange() -> Bool {
        layoutLock.withLock {
            defer { layoutChanged = false }
            return layoutChanged
        }
    }
    struct Option {
        let key: String
        let title: String
        let values: [String]
        let defaultValue: String
    }

    private(set) var options: [Option] = []
    private var presets: [String: String] = [:]
    private var strings: [String: UnsafeMutablePointer<CChar>] = [:]

    init(presets: [String: String] = [:]) {
        self.presets = presets
    }

    deinit {
        strings.values.forEach { free($0) }
    }

    /// The player's choice (also settable as a launch argument, `-coreOption.<key> <value>`), then
    /// Texel's preset, then the core's default.
    func value(for key: String) -> String? {
        if key == "dolphin_swing_modifier", let enabled = layoutLock.withLock({ swingEnabled }) { return enabled ? "None" : "Disabled" }
        if key == "citra_layout_option", let value = layoutLock.withLock({ threeDSLayout }) {
            // The top-right arrangement is the core's Large Screen layout with its small screen moved up.
            return value == DualScreenLayout.touchTopRightOption ? "large_screen" : value
        }
        if key == "citra_small_screen_position", let value = layoutLock.withLock({ threeDSLayout }) {
            return value == DualScreenLayout.touchTopRightOption ? "top_right" : "bottom_right"
        }
        if key == "citra_large_screen_proportion", let value = layoutLock.withLock({ threeDSLayout }) {
            return value == DualScreenLayout.touchTopRightOption ? "1.50" : "2.00"
        }
        let option = options.first { $0.key == key }
        for candidate in [UserDefaults.standard.string(forKey: "coreOption.\(key)"), presets[key]] {
            if let candidate, option == nil || option!.values.contains(candidate) { return candidate }
        }
        return option?.defaultValue
    }

    /// The same value as a C string that stays valid until the options are replaced.
    func pointer(for key: String) -> UnsafePointer<CChar>? {
        guard let value = value(for: key) else { return nil }
        let slot = key + "=" + value
        if let existing = strings[slot] { return UnsafePointer(existing) }
        let made = strdup(value)!
        strings[slot] = made
        return UnsafePointer(made)
    }

    /// Reads `struct retro_core_options_v2`.
    func declare(v2 data: UnsafeRawPointer) {
        guard let definitions = data.load(fromByteOffset: 8, as: UnsafeRawPointer?.self) else { return }
        // One definition: six strings, 128 (value, label) pairs, then the default value.
        let pointer = MemoryLayout<UnsafeRawPointer?>.stride
        let stride = (6 + 128 * 2 + 1) * pointer
        func string(_ base: UnsafeRawPointer, _ offset: Int) -> String? {
            base.load(fromByteOffset: offset, as: UnsafePointer<CChar>?.self).map { String(cString: $0) }
        }
        var found: [Option] = []
        var entry = definitions
        while let key = string(entry, 0) {
            var values: [String] = []
            for index in 0..<128 {
                guard let value = string(entry, (6 + index * 2) * pointer) else { break }
                values.append(value)
            }
            let fallback = string(entry, (6 + 256) * pointer) ?? values.first ?? ""
            found.append(Option(key: key, title: string(entry, pointer) ?? key, values: values, defaultValue: fallback))
            entry += stride
        }
        options = found
    }

    /// Reads the older `struct retro_variable` list, whose values are "Title; first|second|third".
    func declare(legacy data: UnsafeRawPointer) {
        var found: [Option] = []
        var entry = data.assumingMemoryBound(to: RetroVariable.self)
        while let key = entry.pointee.key, let value = entry.pointee.value {
            let text = String(cString: value)
            let parts = text.split(separator: ";", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let values = (parts.count > 1 ? parts[1] : "").split(separator: "|").map(String.init)
            found.append(Option(key: String(cString: key), title: parts.first ?? "", values: values, defaultValue: values.first ?? ""))
            entry += 1
        }
        options = found
    }
}

/// What the environment callback forwards here: everything the original software-only frontend did not answer.
enum LibretroHost {
    private(set) static var options = CoreOptions()
    private static var kind: LibretroCore.Kind?
    private(set) static var discs: retro_disk_control_callback?

    /// The Vulkan driver shipped in the app, loaded the first time a core needs it.
    private static let vulkanPath = (Bundle.main.privateFrameworksPath ?? "") + "/MoltenVK.framework/MoltenVK"

    /// Call before `retro_set_environment` for each new game.
    static func prepare(for kind: LibretroCore.Kind, overrides: [String: String] = [:]) {
        options = CoreOptions(presets: kind.optionDefaults.merging(overrides) { _, chosen in chosen })
        self.kind = kind
        discs = nil
        // Some cores need support files (fonts, compatibility lists) in the system directory.
        if let assets = kind.bundledAssets {
            let fm = FileManager.default
            let system = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("System", isDirectory: true)
            let target = system.appendingPathComponent(assets.folder, isDirectory: true)
            if !fm.fileExists(atPath: target.path) {
                try? fm.createDirectory(at: system, withIntermediateDirectories: true)
                // Shipped compressed (smaller download) and unpacked here once; older builds carried the folder itself.
                if BundledArchive.contains(assets.resource) {
                    do { try BundledArchive.expand(assets.resource, into: target) }
                    catch { NSLog("texel-emu couldn't unpack %@: %@", assets.resource, error.localizedDescription) }
                } else if let source = Bundle.main.url(forResource: assets.resource, withExtension: nil) {
                    try? fm.copyItem(at: source, to: target)
                }
            }
        }
        texel_log_set_sink { level, message in
            guard let message else { return }
            // Debug and info lines are for development; warnings and errors are always kept.
            #if !DEBUG
            guard level >= 2 else { return }
            #endif
            // Kept for crash reports (CrashReport.swift): the last lines, also after a crash.
            if level >= 1 { CoreLogBuffer.shared.append(level: level, message) }
            NSLog("texel-core [%@] %@", ["debug", "info", "warn", "error"][Int(max(0, min(3, level)))], String(cString: message))
        }
        texel_hw_reset()
        if kind.usesHardwareRender {
            // Cores that load Vulkan themselves look for it by name; on iOS it is inside the app bundle.
            setenv("LIBVULKAN_PATH", vulkanPath, 1)
            kind.driverEnvironment.forEach { setenv($0.key, $0.value, 1) }
            if !texel_hw_load_vulkan(vulkanPath) {
                NSLog("texel-emu hardware render unavailable: %@", String(cString: texel_hw_last_error()))
            }
        }
    }

    /// Returns nil for commands nothing here answers.
    static func environment(_ command: UInt32, _ data: UnsafeMutableRawPointer?) -> Bool? {
        switch command {
        case UInt32(RETRO_ENVIRONMENT_GET_PREFERRED_HW_RENDER) where kind == .flycast:
            // Flycast's iOS build supports GLES only, even if an earlier game loaded MoltenVK.
            guard let data else { return false }
            data.storeBytes(of: UInt32(RETRO_HW_CONTEXT_OPENGLES3.rawValue), as: UInt32.self)
            return true
        case 25 | 0x10000 where kind == .dolphin:
            guard let data else { return false }
            let sensors = retro_sensor_interface(set_sensor_state: { port, action, _ in
                WiiPhoneMotion.shared.request(port: port, action: UInt32(action.rawValue))
            }, get_sensor_input: { port, id in WiiPhoneMotion.shared.value(port: port, id: id) })
            data.storeBytes(of: sensors, as: retro_sensor_interface.self)
            return true
        case 57 where kind == .dolphin: // GET_DISK_CONTROL_INTERFACE_VERSION
            data?.storeBytes(of: UInt32(1), as: UInt32.self)
            return data != nil
        case 58 where kind == .dolphin, 13 where kind == .pcsx: // RETRO_ENVIRONMENT_SET_DISK_CONTROL_INTERFACE
            guard let data else { return false }
            discs = data.load(as: retro_disk_control_callback.self)
            return true
        case RetroEnv.getCoreOptionsVersion:
            data?.storeBytes(of: 2, as: UInt32.self)
            return true
        case RetroEnv.setCoreOptionsV2:
            if let data { options.declare(v2: data) }
            return true
        case RetroEnv.setCoreOptionsV2Intl:
            // { us, local }: the English table is always present.
            if let table = data?.load(as: UnsafeRawPointer?.self) { options.declare(v2: table) }
            return true
        case RetroEnv.setVariables:
            if let data { options.declare(legacy: data) }
            return true
        case RetroEnv.getVariable:
            guard let variable = data?.assumingMemoryBound(to: RetroVariable.self), let key = variable.pointee.key else { return false }
            variable.pointee.value = options.pointer(for: String(cString: key))
            return variable.pointee.value != nil
        case RetroEnv.setSupportNoGame:
            return true
        case RetroEnv.setGeometry where kind == .azahar:
            // The core announces its two-screen layout this way. The size itself arrives with each frame.
            return true
        default:
            guard let data else { return nil }
            let answer = texel_hw_environment(command, data)
            return answer < 0 ? nil : answer != 0
        }
    }

    /// The layer a hardware-rendered core presents into. It exists before any view does, because the
    /// core needs a surface while it loads.
    static func makeLayer(directPS2: Bool = false) -> CAMetalLayer {
        let layer = directPS2 ? PS2MetalLayer() : CAMetalLayer()
        layer.isOpaque = true
        layer.framebufferOnly = true
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = directPS2 ? PS2MetalLayer.output : CGSize(width: 1280, height: 896)
        return layer
    }
}

/// The view behind the game picture. For software cores its own layer shows the frames; for
/// hardware-rendered cores it hosts the session's Metal layer and keeps it the right size.
final class GameSurfaceView: UIView {
    /// Set for cores with a touch screen: touches on the picture are reported to the core as a pointer.
    weak var pointerInput: GameInput? {
        didSet {
            if oldValue !== pointerInput { releaseTouches(from: oldValue) }
            isUserInteractionEnabled = pointerInput != nil
        }
    }

    var tracksBothPanels = false {
        didSet {
            guard oldValue != tracksBothPanels else { return }
            releaseTouches(from: pointerInput)
            isMultipleTouchEnabled = tracksBothPanels
        }
    }

    private var frontTouch: UITouch?
    private var rearTouch: UITouch?

    private func releaseTouches(from input: GameInput?) {
        if frontTouch != nil { input?.setPointer(x: 0.5, y: 0.5, pressed: false) }
        if rearTouch != nil { input?.setRearPointer(x: 0.5, y: 0.5, pressed: false) }
        frontTouch = nil
        rearTouch = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { releaseTouches(from: pointerInput) }
    }

    private func update(_ touch: UITouch, pressed: Bool) {
        guard let pointerInput, bounds.width > 0, bounds.height > 0 else { return }
        let point = touch.location(in: self)
        let crop = layer.contentsRect
        let x = Float(crop.minX + point.x / bounds.width * crop.width)
        let y = Float(crop.minY + point.y / bounds.height * crop.height)
        if touch === frontTouch { pointerInput.setPointer(x: x, y: y, pressed: pressed) }
        else if touch === rearTouch { pointerInput.setRearPointer(x: x, y: y, pressed: pressed) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // For fingers landing together, give the leftmost the first slot. An existing
        // finger keeps its panel when the other lifts or crosses its position.
        let ordered = touches.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            return lhs.location(in: self).x < rhs.location(in: self).x
        }
        for touch in ordered {
            if frontTouch == nil { frontTouch = touch }
            else if tracksBothPanels && rearTouch == nil { rearTouch = touch }
            else { continue }
            update(touch, pressed: true)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { update(touch, pressed: true) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            update(touch, pressed: false)
            if touch === frontTouch { frontTouch = nil }
            if touch === rearTouch { rearTouch = nil }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }

    var hardwareLayer: CALayer? {
        didSet {
            if hardwareLayer !== oldValue, oldValue?.superlayer === layer { oldValue?.removeFromSuperlayer() }
            if let hardwareLayer, hardwareLayer.superlayer !== layer { layer.addSublayer(hardwareLayer) }
            else if hardwareLayer === oldValue { return }
            setNeedsLayout()
        }
    }

    // MARK: Screen effect (software-rendered frames)

    private var effectLayer: ScreenEffectLayer?
    /// The last frame shown through the effect, to draw again after a resize, a new crop or a new effect.
    private var effectFrame: CGImage?

    /// Draws this surface's frames through a screen effect, or plainly for `.none`. Hardware-rendered cores
    /// present on their own layer and ignore it (the PSP's effect is drawn by TexelHardwareRender.c).
    func setScreenEffect(_ effect: ScreenEffect, parameters: SIMD4<Float>) {
        let wanted = hardwareLayer == nil ? effect : .none
        if wanted == .none {
            guard let effectLayer else { return }
            effectLayer.removeFromSuperlayer()
            self.effectLayer = nil
            if layer.contents == nil, let effectFrame { layer.contents = effectFrame }
            effectFrame = nil
            return
        }
        if effectLayer?.effect == wanted, effectLayer?.parameters == parameters { return }
        let effectLayer = effectLayer ?? ScreenEffectLayer()
        effectLayer.configure(wanted, parameters: parameters)
        if effectLayer.superlayer !== layer {
            layer.addSublayer(effectLayer)
            self.effectLayer = effectLayer
            if let contents = layer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                effectFrame = (contents as! CGImage)
            }
            setNeedsLayout()
        }
        redrawEffect()
    }

    /// Shows a software frame: through the effect when there is one, else as the layer's image.
    static func show(_ image: CGImage, on layer: CALayer?) {
        guard let layer else { return }
        if let view = layer.delegate as? GameSurfaceView, let effectLayer = view.effectLayer {
            view.effectFrame = image
            if effectLayer.draw(image, crop: layer.contentsRect) {
                if layer.contents != nil { layer.contents = nil }
                return
            }
        }
        layer.contents = image
    }

    /// Draws the last frame again (the crop or size changed).
    func redrawEffect() {
        guard let effectLayer, let effectFrame else { return }
        if effectLayer.draw(effectFrame, crop: layer.contentsRect) { layer.contents = nil }
    }

    private func layoutEffect() {
        guard let effectLayer, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.screen.scale ?? traitCollection.displayScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectLayer.frame = bounds
        effectLayer.contentsScale = scale
        effectLayer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        CATransaction.commit()
        redrawEffect()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutEffect()
        guard let metal = hardwareLayer as? CAMetalLayer, metal.superlayer === layer, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.screen.scale ?? traitCollection.displayScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.frame = bounds
        metal.contentsScale = scale
        let pixels = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        metal.drawableSize = metal is PS2MetalLayer ? PS2MetalLayer.outputSize(for: pixels) : pixels
        CATransaction.commit()
        texel_hw_set_drawable_size(UInt32(metal.drawableSize.width), UInt32(metal.drawableSize.height))
    }
}
