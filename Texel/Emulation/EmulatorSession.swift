import CoreGraphics
import Foundation
import Observation
import QuartzCore
import UIKit
import ZIPFoundation
import Metal
import GameController

typealias CapturedGameText = (image: CGImage, screens: GameTextScreens)

/// One OCR consumer, completed exactly once by its video callback, timeout or cancellation.
final class ThreeDSTextFrameRequest: @unchecked Sendable {
    let fallback: GameTextScreens
    let result = AsyncStream<CapturedGameText>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let lock = NSLock()
    private var open = true

    init(fallback: GameTextScreens) { self.fallback = fallback }

    var isOpen: Bool { lock.withLock { open } }

    func finish(_ frame: CapturedGameText? = nil) {
        let won = lock.withLock {
            guard open else { return false }
            open = false
            return true
        }
        guard won else { return }
        if let frame { result.continuation.yield(frame) }
        result.continuation.finish()
    }
}

// libretro callbacks are plain C function pointers with no context argument, so they reach the running
// session through this one reference. Only one game runs at a time.
private var activeSession: EmulatorSession?

private let systemDirectory: UnsafeMutablePointer<CChar> = {
    let fm = FileManager.default
    let url = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("System", isDirectory: true)
    try? fm.createDirectory(at: url, withIntermediateDirectories: true)
    return strdup(url.path)
}()

#if DEBUG
// A fresh Vita save for device replays, isolated from the player's existing progress.
private let temporaryVitaSaveDirectory: UnsafeMutablePointer<CChar>? = {
    let fm = FileManager.default
    let url = fm.temporaryDirectory.appendingPathComponent("VitaReplay-" + UUID().uuidString, isDirectory: true)
    do {
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return strdup(url.path)
    } catch {
        return nil
    }
}()
#endif

private let environmentCallback: RetroEnvironment = { command, data in
    switch command {
    case RetroEnv.setPixelFormat:
        guard let data, let format = RetroPixelFormat(rawValue: data.load(as: Int32.self)) else { return false }
        activeSession?.pixelFormat = format
        return true
    case RetroEnv.getSystemDirectory, RetroEnv.getSaveDirectory:
        if let directory = activeSession?.gameSystemDirectory {
            data?.storeBytes(of: UnsafePointer(directory.path), as: UnsafePointer<CChar>?.self)
            return true
        }
        if command == RetroEnv.getSaveDirectory, let directory = activeSession?.gameSaveDirectory {
            data?.storeBytes(of: UnsafePointer(directory.path), as: UnsafePointer<CChar>?.self)
            return true
        }
        #if DEBUG
        if command == RetroEnv.getSaveDirectory, activeSession?.input.system == .vita,
           ProcessInfo.processInfo.arguments.contains("-temporaryVitaSave") {
            guard let directory = temporaryVitaSaveDirectory else { return false }
            data?.storeBytes(of: UnsafePointer(directory), as: UnsafePointer<CChar>?.self)
            return true
        }
        #endif
        data?.storeBytes(of: UnsafePointer(systemDirectory), as: UnsafePointer<CChar>?.self)
        return true
    case 51 | 0x10000: // RETRO_ENVIRONMENT_GET_INPUT_BITMASKS
        return true
    case RetroEnv.getCanDupe:
        data?.storeBytes(of: true, as: Bool.self)
        return true
    case RetroEnv.getVariableUpdate:
        let changed = LibretroHost.options.consumeLayoutChange()
        data?.storeBytes(of: changed, as: Bool.self)
        return true
    case RetroEnv.setGeometry, RetroEnv.setSystemAVInfo:
        // Both structures start with the geometry. Only cores shown at their reported aspect use it.
        guard let data, let session = activeSession, session.usesReportedAspect else {
            return LibretroHost.environment(command, data) ?? false
        }
        session.reportedAspect = Double(data.load(fromByteOffset: 16, as: Float.self))
        return true
    case RetroEnv.setHWRender:
        // A core that wants OpenGL ES is served here; any other API goes on to the Vulkan path.
        if let data, let session = activeSession, let hooks = OpenGLRenderContext.adopt(data) {
            session.openGLHooks = hooks
            return true
        }
        return LibretroHost.environment(command, data) ?? false
    default:
        // Core options, the log and hardware rendering.
        return LibretroHost.environment(command, data) ?? false
    }
}

#if DEBUG
private let hardwareTestPattern = ProcessInfo.processInfo.arguments.contains("-hwTestPattern")
#endif

private let videoCallback: RetroVideoRefresh = { data, width, height, pitch in
    if let session = activeSession, session.openGLHooks != nil {
        // RETRO_HW_FRAME_BUFFER_VALID: the frame is in the OpenGL framebuffer, not in memory.
        if let data, Int(bitPattern: data) == -1 { session.receiveOpenGLFrame(width: Int(width), height: Int(height)) }
        return
    }
    if let session = activeSession, session.usesHardwareRender {
        // `data` is a marker here, not pixels: non-nil means the core set a new image.
        #if DEBUG
        // Test hook: `-hwTestPattern` draws a test image in place of the core's frames.
        if hardwareTestPattern {
            if texel_hw_present_test_pattern(), session.frameCount % 60 == 0 {
                NSLog("texel-emu hw test pattern presented=%llu", texel_hw_presented_frames())
            }
            return
        }
        #endif
        session.receiveHardwareFrame(isNew: data != nil, width: Int(width), height: Int(height))
        return
    }
    // A core may report a hardware frame while its context is still being created (Dolphin does).
    // That marker is the address -1 and is not pixels.
    guard let data, UInt(bitPattern: data) != UInt.max else { return }
    activeSession?.receiveFrame(data, width: Int(width), height: Int(height), pitch: pitch)
}

private let audioSampleCallback: RetroAudioSample = { left, right in
    var pair = [left, right]
    activeSession?.audio.push(&pair, frames: 1)
}

private let audioBatchCallback: RetroAudioSampleBatch = { samples, frames in
    if let samples { activeSession?.audio.push(samples, frames: frames) }
    return frames
}

private let inputPollCallback: RetroInputPoll = {
    activeSession?.pollPlayers()
}

private let inputStateCallback: RetroInputState = { port, device, index, id in
    guard let session = activeSession, let input = session.playerInput(port) else { return 0 }
    if device == RetroDevice.pointer && input.system == .vita {
        return input.vitaPointerValue(panel: index, id: id)
    }
    if device == RetroDevice.analog { return input.axis(stick: index, axis: id) }
    if device == RetroDevice.pointer { return session.usesPointer && index == 0 ? input.pointerValue(id: id) : 0 }
    // Device 1 is the standard joypad.
    guard device == RetroDevice.joypad else { return 0 }
    if id == RetroDevice.joypadMask { return Int16(truncatingIfNeeded: input.current) }
    return id < 16 && input.current & (1 << id) != 0 ? 1 : 0
}

/// Runs one game in a libretro core: owns the emulation thread, frame output, audio, input and saves.
@Observable
final class EmulatorSession {
    enum Phase: Equatable {
        case idle, running, paused
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// 1 is normal speed; 2 and 4 are fast-forward.
    var speed = 1 {
        didSet { speedFlag = max(1, speed) }
    }
    /// The frame size the core reported, for layout.
    private(set) var frameSize = CGSize(width: 240, height: 160)
    private(set) var dsScreensSideBySide = false
    private var threeDSLayout = "default"

    var translationScreens: GameTextScreens {
        switch input.system {
        case .nds: return .ds
        case .n3ds: return .threeDS(DualScreenLayout.allCases.first { $0.azaharOption == threeDSLayout })
        default: return .single
        }
    }

    func setThreeDSLayout(_ value: String) {
        threeDSLayout = value
        if input.system == .n3ds { LibretroHost.options.setThreeDSLayout(value) }
    }
    /// Frames actually produced per second, measured over the last second.
    private(set) var measuredFPS: Double = 0
    private(set) var discCount = 0
    private(set) var discNumber = 0
    private var playlistDiscNumbers: [Int] = []

    @ObservationIgnored let audio = GameAudio()
    @ObservationIgnored let input = GameInput()
    @ObservationIgnored private var additionalInputs: [GameInput] = []
    @ObservationIgnored private var seats: [GCController?] = []
    @ObservationIgnored private var activeSecondaryPorts: [Int] = []
    @ObservationIgnored private var playerCount = 1
    @ObservationIgnored private var motionPlus = false
    @ObservationIgnored private var wiiController = WiiController.nunchuk

    fileprivate func playerInput(_ port: UInt32) -> GameInput? {
        if port == 0 { return input }
        return port <= UInt32(additionalInputs.count) ? additionalInputs[Int(port) - 1] : nil
    }

    fileprivate func pollPlayers() {
        input.poll(seats.first.flatMap { $0?.extendedGamepad })
        for port in activeSecondaryPorts {
            additionalInputs[port - 1].poll(seats[port]?.extendedGamepad, includeMenu: true)
        }
    }

    private static func fourControllerSeats(_ assigned: [GCController?]) -> [GCController?] {
        var seats = Array(assigned.prefix(4))
        seats.append(contentsOf: repeatElement(nil, count: 4 - seats.count))
        return seats
    }

    func updatePlayers(_ assigned: [GCController?], motionPlus: Bool, wiiController: WiiController = .nunchuk) {
        input.wiiController = wiiController
        // Only mutate the roster between core frames (including hot-plug and pause).
        guard let core else { seats = assigned; self.motionPlus = motionPlus; self.wiiController = wiiController; return }
        let controllers = Self.fourControllerSeats(assigned)
        withCore {
            let previous = self.seats
            let changedType = self.motionPlus != motionPlus || self.wiiController != wiiController
            self.motionPlus = motionPlus
            self.wiiController = wiiController
            // The Classic Controller has a right stick of its own; with the Remote it aims the pointer.
            let pointerStick = core.kind == .dolphin && self.input.system == .wii && wiiController != .classic
            for player in [self.input] + self.additionalInputs {
                player.wiiController = wiiController
                player.stickDrivesPointer = pointerStick
            }
            self.seats = controllers
            if self.input.system == .vita, previous.first.flatMap({ $0 }) !== controllers.first.flatMap({ $0 }) {
                self.input.bindVitaTouchpad(VitaRearTouchpad(controller: controllers.first.flatMap { $0 }))
            }
            self.activeSecondaryPorts = (1..<self.playerCount).filter { controllers[$0] != nil }
            for port in 1..<self.playerCount where previous[port] != nil && controllers[port] == nil {
                self.additionalInputs[port - 1].releaseAll()
                self.additionalInputs[port - 1].poll(nil)
            }
            for index in 0..<self.playerCount where changedType || previous[index] !== controllers[index] {
                self.connectPort(index, core: core)
            }
        }
    }

    @ObservationIgnored private var phoneMotion = false

    func setPhoneMotion(_ enabled: Bool) {
        phoneMotion = enabled
        WiiPhoneMotion.shared.configure(enabled: enabled, paused: phase == .paused)
        if let core, input.system == .wii { withCore { self.connectPort(0, core: core) } }
    }

    func setRearTouch(_ rear: Bool) {
        withCore { self.input.setVitaRearOnly(rear) }
    }

    func setSwing(_ enabled: Bool) {
        let update = {
            for player in [self.input] + self.additionalInputs { player.sticksSwing = enabled }
            LibretroHost.options.setSwing(enabled)
        }
        if core == nil { input.sticksSwing = enabled } else { withCore(update) }
    }

    private func connectPort(_ index: Int, core: LibretroCore) {
        let system = input.system
        let type = system == .wii && core.kind == .dolphin ? wiiController.device(motionPlus: motionPlus) : core.kind.controllerDevice(for: system)
        if index == 0 && type == nil { return }
        let connected = index == 0 || seats[index] != nil
        core.setControllerPortDevice?(UInt32(index), connected ? type ?? RetroDevice.joypad : 0)
    }

    /// The layer frames are drawn into. Set by the screen view.
    // Retain the last software image on the main thread when a display scene is replaced mid-pause.
    @ObservationIgnored private(set) var presentedSoftwareFrame: CGImage?
    @ObservationIgnored weak var tvDisplayLayer: CALayer?
    @ObservationIgnored weak var displayLayer: CALayer?
    /// A DS skin can place each half of the same emulated frame on a separate surface.
    @ObservationIgnored weak var secondaryDisplayLayer: CALayer?
    /// The Metal layer a hardware-rendered core presents into. Nil for software cores. The screen view hosts it.
    private(set) var hardwareLayer: CAMetalLayer?
    @ObservationIgnored fileprivate var usesHardwareRender = false
    @ObservationIgnored private var usesDirectPS2Metal = false
    @ObservationIgnored private var ambientSerial: UInt64 = 0
    @ObservationIgnored private var ambientSource: ObjectIdentifier?

    /// Ambient glow, from the main thread: the newest tiny copy of the picture (BGRA, top row first) if it changed since
    /// the last call, and a request for the next one. Hardware cores scale it down on the GPU while presenting; software
    /// cores shrink the frame they last displayed.
    func ambientSample() -> (pixels: [UInt8], width: Int, height: Int)? {
        if usesHardwareRender {
            guard !usesDirectPS2Metal else { return nil }
            let width = Int(TEXEL_HW_AMBIENT_WIDTH), height = Int(TEXEL_HW_AMBIENT_HEIGHT)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let serial = pixels.withUnsafeMutableBytes { texel_hw_copy_ambient($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
            texel_hw_request_ambient()
            guard serial != 0, serial != ambientSerial else { return nil }
            ambientSerial = serial
            return (pixels, width, height)
        }
        guard let frame = presentedSoftwareFrame, ObjectIdentifier(frame) != ambientSource else { return nil }
        ambientSource = ObjectIdentifier(frame)
        let width = 64, height = 36
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (pixels, width, height) : nil
    }
    /// True while the running core takes touches on the game picture (a console with a touch screen).
    @ObservationIgnored private(set) var usesPointer = false
    @ObservationIgnored private var hardwareFrameSize = CGSize.zero
    /// Set when the core asked for an OpenGL ES context. Its context lives on the emulation thread.
    @ObservationIgnored fileprivate var openGLHooks: OpenGLRenderContext.Hooks?
    /// Set for cores whose frames are not square-pixelled; see `LibretroCore.Kind.usesReportedAspect`.
    @ObservationIgnored fileprivate var usesReportedAspect = false
    /// Width over height as the core last reported it, or 0.
    @ObservationIgnored fileprivate var reportedAspect = 0.0
    @ObservationIgnored private var openGLContext: OpenGLRenderContext?
    @ObservationIgnored private var openGLFrames = 0
    @ObservationIgnored private var threadFinished = DispatchSemaphore(value: 0)
    /// Work the main thread handed to the emulation thread (see `withCore`).
    @ObservationIgnored private var threadJobs: [() -> Void] = []
    @ObservationIgnored private let jobLock = NSLock()
    /// Set for cores that must be saved and loaded from the thread that runs them (Dolphin on one thread
    /// hands the work to "the CPU thread", which is this one, and waits for it).
    @ObservationIgnored private var runsCoreWorkOnThread = false

    @ObservationIgnored fileprivate var pixelFormat: RetroPixelFormat = .xrgb1555
    private(set) var displayedVitaFrame = false
    @ObservationIgnored private var vitaSystemAccess: VitaSystemFiles.Access?
    @ObservationIgnored private var core: LibretroCore?
    @ObservationIgnored private var gameID = UUID()
    @ObservationIgnored private var romData = Data()
    @ObservationIgnored private var thread: Thread?
    @ObservationIgnored private let coreLock = NSLock()
    @ObservationIgnored private var stopFlag = false
    @ObservationIgnored private var pauseFlag = false
    @ObservationIgnored private var speedFlag = 1
    @ObservationIgnored private var presentFrame = true
    @ObservationIgnored private var fps = 60.0
    @ObservationIgnored private var pixels = [UInt32]()
    @ObservationIgnored private var lastImage: CGImage?
    @ObservationIgnored private var snapshotSerial: UInt64 = 0
    // jobLock protects the registered request. Only the emulation thread arms or consumes nextTextFrame.
    @ObservationIgnored private var registeredTextFrame: ThreeDSTextFrameRequest?
    @ObservationIgnored private var nextTextFrame: ThreeDSTextFrameRequest?
    @ObservationIgnored private var pendingScreenshot: (done: DispatchSemaphore, pause: Bool)?
    @ObservationIgnored private var lastBatterySave = Data()
    @ObservationIgnored private(set) var frameCount = 0
    /// Quick-rewind snapshots captured between frames when the player has access.
    @ObservationIgnored let history = RewindHistory()
    @ObservationIgnored private var historyEnabled = false
    func setRewindEnabled(_ enabled: Bool) {
        coreLock.withLock {
            historyEnabled = enabled
            if !enabled { history.clear() }
        }
    }
    @ObservationIgnored private var lastHistoryFrame = 0
    @ObservationIgnored private var rewindFrame = 0
    var rewindTime: Double { withCore { Double(self.rewindFrame) / self.fps } }

    // MARK: Lifecycle

    @ObservationIgnored fileprivate var gameSystemDirectory: CoreSaveDirectory?
    @ObservationIgnored fileprivate var gameSaveDirectory: CoreSaveDirectory?
    var translatedLines: [GameTextLine] = []
    private(set) var gamePreferences = GamePreferences()
    /// LCD grid, CRT or scanlines over the picture; the screen views draw it (software frames) or the hardware
    /// presenter does (PSP). Game settings can change it while the game runs.
    private(set) var screenEffect = ScreenEffect.none
    @ObservationIgnored private(set) var screenEffectParameters = SIMD4<Float>.zero

    /// Set when the game has run below full speed for a while with an effect on; the player offers to turn it off.
    private(set) var screenEffectSlowdown = false
    @ObservationIgnored private var effectSpeedWatch = ScreenEffectSpeedWatch()
    @ObservationIgnored private var keepsEffectWhenSlow = false

    func setScreenEffect(_ effect: ScreenEffect, for system: GameSystem, keepWhenSlow: Bool = false) {
        let effect = ScreenEffect.supports(system) ? effect : .none
        screenEffectParameters = effect.parameters(for: system)
        keepsEffectWhenSlow = keepWhenSlow
        if screenEffect != effect {
            screenEffect = effect
            effectSpeedWatch = ScreenEffectSpeedWatch()
        }
        if screenEffectSlowdown { screenEffectSlowdown = false }
        if system == .psp { texel_hw_set_screen_effect(effect.hardwareCode, screenEffectParameters.x, screenEffectParameters.y) }
    }

    /// The player kept the effect after the slowdown notice (or let it pass): no more notices this session.
    func dismissScreenEffectSlowdown() {
        screenEffectSlowdown = false
        keepsEffectWhenSlow = true
    }

    /// Once a second, on the main thread.
    private func watchEffectSpeed(_ measured: Double) {
        let counting = screenEffect != .none && !keepsEffectWhenSlow && !screenEffectSlowdown && phase == .running && speed == 1
        if effectSpeedWatch.record(framesPerSecond: measured, fullSpeed: fps, counting: counting) {
            NSLog("texel-effect: %@ on, game at %.1f of %.1f fps; offering to turn it off", screenEffect.rawValue, measured, fps)
            screenEffectSlowdown = true
        }
    }
    var dsTopScreenOnTV = false

    func start(game: Game, fileURL: URL) {
        start(game: game, fileURL: fileURL, discNumbers: [])
    }

    func start(game: Game, fileURL: URL, discNumbers: [Int]) {
        guard phase == .idle else { return }
        playlistDiscNumbers = discNumbers
        presentedSoftwareFrame = nil
        lastImage = nil
        snapshotSerial = 0
        dsScreensSideBySide = false
        #if DEBUG
        // Screenshot mode: a reel of prepared pictures plays in place of a game, for any console.
        let stillPicture = ScreenshotMode.isOn && fileURL.pathExtension == StillCore.fileExtension
        #else
        let stillPicture = false
        #endif
        guard let kind = stillPicture ? LibretroCore.Kind.mgba : LibretroCore.Kind.forSystem(game.system) else {
            phase = .failed(String(format: "The %@ core isn't in this build yet.".localized, game.system.name))
            return
        }
        do {
            #if DEBUG
            let core = try stillPicture ? LibretroCore(stillPictureAs: kind) : LibretroCore(kind: kind)
            #else
            let core = try LibretroCore(kind: kind)
            #endif
            // Cores that open the file themselves get only its path.
            romData = kind.needsFullPath ? Data() : try Data(contentsOf: fileURL, options: .mappedIfSafe)
            gameID = game.id
            history.clear()
            lastHistoryFrame = 0
            rewindFrame = 0
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            gameSystemDirectory = kind == .armsx2 ? try CoreSaveDirectory(GameMemoryCards.preparePS2(for: game.id, support: support)) : nil
            if kind == .flycast {
                gameSaveDirectory = try CoreSaveDirectory(support.appendingPathComponent("MemoryCards/Dreamcast/" + game.id.uuidString))
            } else { gameSaveDirectory = nil }
            activeSession = self
            gamePreferences = GamePreferences.read(game.id)
            effectSpeedWatch = ScreenEffectSpeedWatch()
            setScreenEffect(gamePreferences.screenEffect(for: game.system), for: game.system,
                            keepWhenSlow: gamePreferences.keepsScreenEffectWhenSlow == true)
            dsTopScreenOnTV = game.system == .nds && gamePreferences.dsTopScreenOnTV == true
            LibretroHost.prepare(for: kind, overrides: gamePreferences.launchOptions(for: game.system, kind: kind))
            // Engines that take the game language from the environment (the Vita's) read it when the game loads.
            if let language = GameLanguage.environment(for: game.system, language: gamePreferences.language(for: game.system)) {
                setenv(language.name, language.value, 1)
            }
            if kind == .armsx2 {
                // The game's own settings file: ARMSX2 has no core option for HD texture replacement.
                TexturePacks.setPS2Replacements(gamePreferences.hdTextures == true,
                                                settings: GameMemoryCards.ps2Root(for: game.id, support: support))
            }
            if game.system == .wii { LibretroHost.options.setSwing(input.sticksSwing) }
            if kind == .azahar { LibretroHost.options.setThreeDSLayout(threeDSLayout) }
            usesHardwareRender = false
            openGLHooks = nil
            threadFinished = DispatchSemaphore(value: 0)
            threadExited = false
            input.system = game.system
            usesReportedAspect = kind.usesReportedAspect || stillPicture
            usesPointer = kind.usesPointer
            runsCoreWorkOnThread = kind == .dolphin
            input.pointerCalibration = kind.pointerCalibration
            input.stickDrivesPointer = kind == .dolphin && game.system == .wii && wiiController != .classic
            reportedAspect = 0
            #if os(iOS) && !targetEnvironment(simulator)
            let environment = ProcessInfo.processInfo.environment
            let directMetal = kind == .armsx2 && core.setPS2MetalLayer != nil
                && core.pausePS2Metal != nil && core.capturePS2Metal != nil
                && environment["TEXEL_DIRECT_METAL"] != "0"
                && GameIdentifier.serial(primary: fileURL, extras: [], system: .ps2) == "SCUS97399"
                && Self.canLoadPS2MetalShaders()
            #else
            let directMetal = false
            #endif
            let layer = kind.usesHardwareRender ? LibretroHost.makeLayer(directPS2: directMetal) : nil
            if directMetal, let layer {
                core.setPS2MetalLayer?(Unmanaged.passUnretained(layer).toOpaque())
            }

            core.setEnvironment(environmentCallback)
            // Mesen's setters install callbacks on objects constructed by retro_init.
            let initializesFirst = kind == .mesen || kind == .mesens
            if initializesFirst { core.initialize() }
            core.setVideoRefresh(videoCallback)
            core.setAudioSample(audioSampleCallback)
            core.setAudioSampleBatch(audioBatchCallback)
            core.setInputPoll(inputPollCallback)
            core.setInputState(inputStateCallback)
            if !initializesFirst { core.initialize() }
            // Flycast reads its Maple accessories before loading the disc. Other cores
            // connect theirs afterward. An unassigned session uses the current pad in port 1.
            seats = Self.fourControllerSeats(seats.isEmpty ? [GCController.current] : seats)
            if kind == .flycast {
                for index in 0..<4 { connectPort(index, core: core) }
            }

            if kind == .vita {
                displayedVitaFrame = false
                let license = VitaContent.at(fileURL).flatMap { VitaLicenseStore().resolve(for: $0, launchFile: fileURL) }
                // Without a license the game is told it is the full version (SKU flag 3), not a trial.
                core.setVitaSKUFlag?(license?.skuFlag ?? 3)
                vitaSystemAccess = ProcessInfo.processInfo.environment["TEXEL_VITA_SYSTEM_FILES"] == "none"
                    ? nil : VitaSystemFiles().accessForPlay()
                #if DEBUG
                NSLog("texel-vita system services: %@", vitaSystemAccess == nil ? "built-in" : "personal firmware")
                #endif
                if let path = vitaSystemAccess?.root.path {
                    path.withCString { core.setVitaSystemRoot?($0) }
                } else {
                    core.setVitaSystemRoot?(nil)
                }
            }
            let loaded = fileURL.path.withCString { path in
                romData.withUnsafeBytes { bytes -> Bool in
                    var info = RetroGameInfo(path: path, data: kind.needsFullPath ? nil : bytes.baseAddress, size: bytes.count, meta: nil)
                    return withUnsafePointer(to: &info) { core.loadGame(UnsafeRawPointer($0)) }
                }
            }
            guard loaded else {
                let detail = kind == .vita ? core.bootError?().map { String(cString: $0) } : nil
                core.deinitialize()
                core.setPS2MetalLayer?(nil)
                activeSession = nil
                if let detail { throw LibretroError.guest(detail) }
                throw LibretroError.loadFailed
            }
            // Some cores start with no controller plugged in.
            if game.system == .vita { input.bindVitaTouchpad(VitaRearTouchpad(controller: seats[0])) }
            playerCount = game.system.controllerPortCount
            additionalInputs = (1..<playerCount).map { _ in
                let player = GameInput()
                player.system = game.system
                player.sticksSwing = input.sticksSwing
                player.stickDrivesPointer = input.stickDrivesPointer
                player.wiiController = input.wiiController
                player.pointerCalibration = input.pointerCalibration
                return player
            }
            activeSecondaryPorts = (1..<playerCount).filter { seats[$0] != nil }
            if kind != .flycast {
                for index in 0..<playerCount { connectPort(index, core: core) }
            }
            if directMetal, let layer {
                hardwareLayer = layer
                frameSize = layer.drawableSize
                usesHardwareRender = true
                usesDirectPS2Metal = true
                NSLog("texel-native displaying direct Metal layer")
            } else if texel_hw_requested() {
                // The core asked for a GPU context while loading. Build it now, on the layer the screen view will host.
                // Game settings › Enhancements › Sharper upscaling: MetalFX spatial upscaling of the core's picture.
                // Unset, it follows the performance profile (on in Performance).
                texel_hw_set_upscaler(gamePreferences.usesMetalFX(for: game.system) ? 1 : 0)
                #if DEBUG
                // Test hook: `-metalFX 1` upscales hardware-rendered frames with MetalFX spatial (0 turns it off).
                if UserDefaults.standard.object(forKey: "metalFX") != nil {
                    texel_hw_set_upscaler(Int32(UserDefaults.standard.integer(forKey: "metalFX")))
                }
                #endif
                let size = layer?.drawableSize ?? .zero
                guard let layer, texel_hw_context_create(Unmanaged.passUnretained(layer).toOpaque(), UInt32(size.width), UInt32(size.height)) else {
                    let reason = String(cString: texel_hw_last_error())
                    core.unloadGame()
                    texel_hw_context_destroy()
                    core.deinitialize()
                    activeSession = nil
                    throw LibretroError.hardwareContext(reason)
                }
                usesHardwareRender = true
                hardwareLayer = layer
            }

            var av = RetroSystemAVInfo()
            withUnsafeMutablePointer(to: &av) { core.getSystemAVInfo(UnsafeMutableRawPointer($0)) }
            fps = av.fps > 1 ? av.fps : 60
            if usesReportedAspect, reportedAspect <= 0 { reportedAspect = Double(av.aspectRatio) }
            frameSize = displaySize(width: Int(av.baseWidth), height: Int(av.baseHeight))
            self.core = core
            discCount = Int(LibretroHost.discs?.get_num_images?() ?? 0)
            discNumber = numberOnDisc(at: LibretroHost.discs?.get_image_index?() ?? 0)
            if game.system.cheatDirectory != nil { Self.installCheats(GameCheat.saved(for: game.id), system: game.system, core: core) }
            restoreBatterySave()
            audio.start(sampleRate: av.sampleRate)

            stopFlag = false
            pauseFlag = false
            phase = .running
            let thread = Thread { [weak self] in self?.runLoop() }
            thread.name = "texel.emulation"
            thread.qualityOfService = .userInteractive
            self.thread = thread
            thread.start()
        } catch {
            vitaSystemAccess = nil
            phase = .failed(error.localizedDescription)
        }
    }

    #if os(iOS) && !targetEnvironment(simulator)
    private static func canLoadPS2MetalShaders() -> Bool {
        guard let frameworks = Bundle.main.privateFrameworksURL,
              let bundle = Bundle(url: frameworks.appendingPathComponent("armsx2_libretro.framework")),
              let shaders = bundle.url(forResource: "Metal23", withExtension: "metallib"),
              let device = MTLCreateSystemDefaultDevice() else { return false }
        return (try? device.makeLibrary(URL: shaders)) != nil
    }
    #endif

    func pause() {
        guard phase == .running else { return }
        retireTextFrame()
        if input.system == .vita {
            withCore {
                self.pauseFlag = true
                self.input.setVitaTouchPaused(true)
            }
        } else if capturesVulkanOnDemand {
            _ = vulkanScreenshot(pausing: true)
        } else { pauseFlag = true }
        if phoneMotion { WiiPhoneMotion.shared.configure(enabled: true, paused: true) }
        if discCount > 1, let index = LibretroHost.discs?.get_image_index { discNumber = numberOnDisc(at: withCore { index() }) }
        if usesDirectPS2Metal { withCore { self.core?.pausePS2Metal?(true) } }
        phase = .paused
        audio.flush()
        persistBatterySaveIfChanged()
    }

    func resume() {
        if phoneMotion { WiiPhoneMotion.shared.configure(enabled: true) }
        guard phase == .paused else { return }
        if input.system == .vita { input.setVitaTouchPaused(false) }
        if usesDirectPS2Metal { withCore { self.core?.pausePS2Metal?(false) } }
        pauseFlag = false
        phase = .running
    }

    /// Stops the game, writes the battery save and unloads the core.
    func stop() {
        retireTextFrame()
        if phoneMotion { WiiPhoneMotion.shared.configure(enabled: false) }
        guard let core else { return }
        stopFlag = true
        if openGLHooks != nil {
            // The core's teardown makes OpenGL calls, so the emulation thread, which owns the context, does it.
            threadFinished.wait()
            openGLHooks = nil
        } else {
            coreLock.lock()
            persistBatterySave()
            // PPSSPP deletes its graphics context in retro_unload_game. Let it release its
            // Vulkan resources while the frontend device and the core callback are still valid.
            if usesHardwareRender && input.system == .psp { texel_hw_notify_context_destroy() }
            core.unloadGame()
            core.setPS2MetalLayer?(nil)
            usesDirectPS2Metal = false
            if usesHardwareRender {
                texel_hw_context_destroy()
                usesHardwareRender = false
                hardwareLayer = nil
            }
            core.deinitialize()
            coreLock.unlock()
        }
        audio.stop()
        input.releaseAll()
        self.core = nil
        vitaSystemAccess = nil
        if activeSession === self { activeSession = nil }
        phase = .idle
    }

    // MARK: Emulation thread

    private func runLoop() {
        var next = CACurrentMediaTime()
        var windowStart = next
        var windowFrames = 0
        var windowVblanks = core?.vblankCount?() ?? 0
        var bootFailure: String?
        if let hooks = openGLHooks {
            openGLContext = OpenGLRenderContext()
            if openGLContext == nil { bootFailure = LibretroError.hardwareContext("OpenGL ES 3 isn't available.").localizedDescription }
            else { hooks.contextReset?() }
        }
        defer {
            if let hooks = openGLHooks, let core {
                threadExited = true
                runThreadJobs()
                core.unloadGame()
                core.deinitialize()
                hooks.contextDestroy?()
                openGLContext?.tearDown()
                openGLContext = nil
                if let bootFailure {
                    // Nothing is running: report it the way a failed load is reported.
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.audio.stop()
                        self.openGLHooks = nil
                        self.core = nil
                        if activeSession === self { activeSession = nil }
                        self.phase = .failed(bootFailure)
                    }
                }
                threadFinished.signal()
            } else if input.system == .vita, let bootFailure, let failedCore = core {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.core === failedCore, !self.stopFlag else { return }
                    self.stop()
                    self.phase = .failed(bootFailure)
                }
            } else if runsCoreWorkOnThread {
                // Anything still queued runs now; later requests run on the caller's thread.
                jobLock.lock()
                threadExited = true
                jobLock.unlock()
                runThreadJobs()
            }
        }
        while !stopFlag, bootFailure == nil {
            runThreadJobs()
            if pauseFlag {
                Thread.sleep(forTimeInterval: 0.01)
                next = CACurrentMediaTime()
                continue
            }
            let steps = speedFlag
            coreLock.lock()
            if !stopFlag, let core {
                for step in 0..<steps {
                    presentFrame = step == steps - 1
                    core.run()
                }
                if let message = core.bootError?() {
                    bootFailure = String(cString: message)
                    NSLog("texel-emu boot failed: %@", bootFailure ?? "")
                }
            }
            rewindFrame += steps
            if !stopFlag, historyEnabled, !history.isUnavailable, rewindFrame - lastHistoryFrame >= RewindHistory.interval {
                lastHistoryFrame = rewindFrame
                recordHistory()
            }
            coreLock.unlock()
            if bootFailure != nil { break }
            frameCount += steps
            windowFrames += steps

            let now = CACurrentMediaTime()
            if now - windowStart >= 1 {
                var measured = Double(windowFrames) / (now - windowStart)
                if let vblanks = core?.vblankCount?() {
                    // This core emulates on its own thread: its speed is the vertical blanks it got through.
                    measured = Double(vblanks &- windowVblanks) / (now - windowStart)
                    #if DEBUG
                    NSLog("texel-ps2 emulatedFPS=%.1f speed=%.0f%% drawnFrames=%d", measured, measured / fps * 100, openGLFrames)
                    #endif
                    windowVblanks = vblanks
                    openGLFrames = 0
                }
                windowStart = now
                windowFrames = 0
                if usesHardwareRender && !usesDirectPS2Metal && !capturesVulkanOnDemand { refreshHardwareSnapshot() }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-snapshot") {
                    if capturesVulkanOnDemand { refreshHardwareSnapshot() }
                    writeDebugSnapshot()
                }
                #endif
                #if DEBUG
                NSLog("texel-emu frames=%d fps=%.1f audioFrames=%d speed=%d", frameCount, measured, audio.totalFrames, steps)
                #endif
                DispatchQueue.main.async { [weak self] in
                    self?.measuredFPS = measured
                    self?.watchEffectSpeed(measured)
                }
                if frameCount % 600 < steps * 60 { persistBatterySaveIfChanged() }
            }

            next += 1 / fps
            let wait = next - CACurrentMediaTime()
            if wait > 0 {
                Thread.sleep(forTimeInterval: wait)
            } else if wait < -0.25 {
                next = CACurrentMediaTime()
            }
        }
    }

    /// Reads back the frame an OpenGL ES core drew and shows it the way a software core's frame is shown.
    fileprivate func receiveOpenGLFrame(width: Int, height: Int) {
        openGLFrames += 1
        guard presentFrame, width > 0, height > 0, let openGLContext else { return }
        openGLContext.readFrame(width: width, height: height) { base, width, height in
            if pixels.count != width * height { pixels = [UInt32](repeating: 0, count: width * height) }
            let pitch = width * 4
            // RGBA rows, bottom row first: flip to top row first.
            pixels.withUnsafeMutableBytes { target in
                for y in 0..<height {
                    memcpy(target.baseAddress! + y * pitch, base + (height - 1 - y) * pitch, pitch)
                }
            }
            present(width: width, height: height, rgba: true)
        }
    }

    /// Converts the core's frame to BGRA and hands it to the display layer.
    fileprivate func receiveFrame(_ data: UnsafeRawPointer, width: Int, height: Int, pitch: Int) {
        guard presentFrame, width > 0, height > 0 else { return }
        if pixelFormat != .xrgb8888 && pixels.count != width * height { pixels = [UInt32](repeating: 0, count: width * height) }
        switch pixelFormat {
        case .rgb565:
            for y in 0..<height {
                let row = data.advanced(by: y * pitch).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    let p = UInt32(row[x])
                    let r = (p >> 11) & 0x1F, g = (p >> 5) & 0x3F, b = p & 0x1F
                    pixels[y * width + x] = 0xFF00_0000 | ((r << 3 | r >> 2) << 16) | ((g << 2 | g >> 4) << 8) | (b << 3 | b >> 2)
                }
            }
        case .xrgb1555:
            for y in 0..<height {
                let row = data.advanced(by: y * pitch).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    let p = UInt32(row[x])
                    let r = (p >> 10) & 0x1F, g = (p >> 5) & 0x1F, b = p & 0x1F
                    pixels[y * width + x] = 0xFF00_0000 | ((r << 3 | r >> 2) << 16) | ((g << 3 | g >> 2) << 8) | (b << 3 | b >> 2)
                }
            }
        case .xrgb8888:
            // Core Graphics skips the X channel. Own the pixels before returning them to libretro.
            let (rowBytes, overflow) = width.multipliedReportingOverflow(by: 4)
            guard !overflow, pitch >= rowBytes, height <= Int.max / pitch else { return }
            let byteCount = rowBytes * height
            let frame: Data
            if pitch == rowBytes {
                frame = Data(bytes: data, count: byteCount)
            } else {
                var packed = Data(count: byteCount)
                packed.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                    guard let destination = buffer.baseAddress else { return }
                    for y in 0..<height {
                        destination.advanced(by: y * rowBytes).copyMemory(from: data.advanced(by: y * pitch), byteCount: rowBytes)
                    }
                }
                frame = packed
            }
            present(width: width, height: height, frame: frame)
            return
        }
        present(width: width, height: height)
    }

    private static func hardwareSnapshot(after previous: UInt64) -> (image: CGImage, serial: UInt64)? {
        var width: UInt32 = 0, height: UInt32 = 0
        let serial = texel_hw_copy_capture(nil, 0, &width, &height)
        guard serial != 0, serial != previous, width > 0, height > 0 else { return nil }
        var data = Data(count: Int(width) * Int(height) * 4)
        let copied = data.withUnsafeMutableBytes {
            texel_hw_copy_capture($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &width, &height)
        }
        guard copied != 0, let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: Int(width) * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return (image, copied)
    }

    /// Existing hardware rewind/thumbnail consumers retain their last presentation.
    private func refreshHardwareSnapshot() {
        if let captured = Self.hardwareSnapshot(after: snapshotSerial) {
            lastImage = captured.image
            snapshotSerial = captured.serial
        }
        texel_hw_request_capture()
    }

    private var capturesVulkanOnDemand: Bool {
        usesHardwareRender && (input.system == .psp || input.system == .n3ds)
    }

    /// Save and pause callers need the final naturally presented frame. A hidden surface may no longer
    /// present, so the previous snapshot remains available when no new drawable arrives in time.
    private func vulkanScreenshot(pausing: Bool) -> CGImage? {
        let done = DispatchSemaphore(value: 0)
        let requested = withCore {
            guard !self.pauseFlag else { return false }
            self.pendingScreenshot = (done, pausing)
            texel_hw_request_capture()
            return true
        }
        if requested { _ = done.wait(timeout: .now() + .milliseconds(100)) }
        return withCore {
            if self.pendingScreenshot?.done === done { self.pendingScreenshot = nil }
            if pausing { self.pauseFlag = true }
            if let captured = Self.hardwareSnapshot(after: self.snapshotSerial) {
                self.lastImage = captured.image
                self.snapshotSerial = captured.serial
            }
            return self.lastImage
        }
    }

    /// The native rectangles are owned by the core that supplied this same video callback.
    private func completeTextFrame(_ request: ThreeDSTextFrameRequest, image: CGImage?) {
        guard let image, request.isOpen else { request.finish(); return }
        guard let getRects = core?.threeDSGetScreenRects else {
            request.finish((image, request.fallback))
            return
        }
        var values = [Float](repeating: 0, count: 8)
        let count = values.withUnsafeMutableBufferPointer { getRects($0.baseAddress, UInt32($0.count)) }
        guard (1...2).contains(count) else { request.finish((image, request.fallback)); return }
        let panels = (0..<Int(count)).map { index in
            let i = 4 * index
            return CGRect(x: CGFloat(values[i]), y: CGFloat(values[i + 1]),
                          width: CGFloat(values[i + 2]), height: CGFloat(values[i + 3]))
        }
        request.finish((image, .panels(panels)))
    }

    private func retireTextFrame() {
        guard input.system == .n3ds else { return }
        let previous = jobLock.withLock {
            let previous = registeredTextFrame
            registeredTextFrame = nil
            return previous
        }
        previous?.finish()
    }

    /// Register a single capture at the next emulation boundary without acquiring the core lock
    /// on the UI thread. Cancellation and retirement also resolve requests when a surface is hidden.
    @MainActor private func threeDSTextFrame() async throws -> CapturedGameText? {
        try Task.checkCancellation()
        guard activeSession === self, phase == .running else { return nil }
        let request = ThreeDSTextFrameRequest(fallback: translationScreens)
        let currentGame = gameID
        let previous = jobLock.withLock {
            let previous = registeredTextFrame
            registeredTextFrame = request
            threadJobs.append { [weak self] in
                guard let self, self.gameID == currentGame, request.isOpen else { request.finish(); return }
                self.nextTextFrame = request
            }
            return previous
        }
        previous?.finish()
        let timeout = Task {
            try await Task.sleep(for: .milliseconds(350))
            request.finish()
        }
        defer {
            timeout.cancel()
            jobLock.withLock { if registeredTextFrame === request { registeredTextFrame = nil } }
        }
        let frame = await withTaskCancellationHandler {
            await request.result.stream.first { _ in true }
        } onCancel: {
            request.finish()
        }
        try Task.checkCancellation()
        guard activeSession === self, gameID == currentGame, phase == .running,
              jobLock.withLock({ registeredTextFrame === request }) else { return nil }
        return frame
    }

    @MainActor func translationCapture() async throws -> (image: CGImage, screens: GameTextScreens)? {
        if input.system == .n3ds { return try await threeDSTextFrame() }
        guard let image = try await translationFrame() else { return nil }
        return (image, translationScreens)
    }

    /// GPU readback is requested only by a consumer that needs a new presentation.
    @MainActor func translationFrame() async throws -> CGImage? {
        if input.system == .n3ds { return try await threeDSTextFrame()?.image }
        if input.system == .n64 {
            // GLideN64's displayed frame has already been read and flipped by receiveOpenGLFrame.
            guard activeSession === self, phase == .running else { return nil }
            return presentedSoftwareFrame
        }
        guard input.system == .psp else { return presentedSoftwareFrame }
        guard activeSession === self, phase == .running, usesHardwareRender else { return nil }
        var width: UInt32 = 0, height: UInt32 = 0
        let id = gameID
        let previous = texel_hw_copy_capture(nil, 0, &width, &height)
        texel_hw_request_capture()
        let deadline = ContinuousClock.now + .milliseconds(350)
        repeat {
            try await Task.sleep(for: .milliseconds(16))
            guard activeSession === self, gameID == id, phase == .running else { return nil }
            if let captured = Self.hardwareSnapshot(after: previous) { return captured.image }
        } while ContinuousClock.now < deadline
        return nil
    }

    #if DEBUG
    /// Test hook: `-snapshot` keeps Documents/snapshot.png up to date with the game picture.
    private func writeDebugSnapshot() {
        let image = usesDirectPS2Metal ? currentImage : lastImage
        guard let image, let data = UIImage(cgImage: image).pngData() else { return }
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("snapshot.png")
        try? data.write(to: file, options: .atomic)
    }
    #endif

    /// Wraps `pixels` (BGRA, top row first) in an image and puts it on the display layer.
    private func present(width: Int, height: Int, rgba: Bool = false, frame: Data? = nil) {
        let bytes = frame ?? pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: rgba ? CGImageAlphaInfo.noneSkipLast.rawValue : CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return }
        if let request = nextTextFrame {
            nextTextFrame = nil
            completeTextFrame(request, image: image)
        }
        lastImage = image
        let size = displaySize(width: width, height: height)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if self.input.system == .vita && !self.displayedVitaFrame { self.displayedVitaFrame = true }
            if self.input.system == .nds, self.dsScreensSideBySide != (width > height) {
                self.dsScreensSideBySide = width > height
            }
            self.presentedSoftwareFrame = image
            GameSurfaceView.show(image, on: self.displayLayer)
            GameSurfaceView.show(image, on: self.secondaryDisplayLayer)
            GameSurfaceView.show(image, on: self.tvDisplayLayer)
            CATransaction.commit()
            if self.frameSize != size { self.frameSize = size }
        }
    }

    /// A hardware-rendered core finished a frame: put its image on the Metal layer.
    /// The size to lay the picture out at: the frame's own, or its height at the core's reported aspect.
    private func displaySize(width: Int, height: Int) -> CGSize {
        if let ratio = gamePreferences.aspect.ratio { return CGSize(width: (CGFloat(height) * ratio).rounded(), height: CGFloat(height)) }
        guard usesReportedAspect, reportedAspect > 0 else { return CGSize(width: width, height: height) }
        return CGSize(width: (Double(height) * reportedAspect).rounded(), height: Double(height))
    }

    fileprivate func receiveHardwareFrame(isNew: Bool, width: Int, height: Int) {
        guard presentFrame, isNew, width > 0, height > 0 else { return }
        let textRequest = nextTextFrame
        var previous: UInt64 = 0
        if let textRequest {
            nextTextFrame = nil
            if textRequest.isOpen {
                var width: UInt32 = 0, height: UInt32 = 0
                previous = texel_hw_copy_capture(nil, 0, &width, &height)
                texel_hw_request_capture()
            }
        }
        texel_hw_present()
        if let textRequest, textRequest.isOpen {
            completeTextFrame(textRequest, image: Self.hardwareSnapshot(after: previous)?.image)
        }
        if let request = pendingScreenshot {
            pendingScreenshot = nil
            if request.pause { pauseFlag = true }
            request.done.signal()
        }
        let size = displaySize(width: width, height: height)
        guard size != hardwareFrameSize else { return }
        hardwareFrameSize = size
        DispatchQueue.main.async { [weak self] in self?.frameSize = size }
    }

    /// Runs the jobs `withCore` queued. Emulation thread only.
    private func runThreadJobs() {
        jobLock.lock()
        let jobs = threadJobs
        threadJobs = []
        jobLock.unlock()
        jobs.forEach { $0() }
    }

    @ObservationIgnored private var threadExited = false

    /// Calls into the core while it is not running a frame. An OpenGL ES core is only ever touched from the
    /// emulation thread, which owns its context, so the work is passed over and waited for.
    private func withCore<T>(_ work: @escaping () -> T) -> T {
        guard openGLHooks != nil || runsCoreWorkOnThread else {
            coreLock.lock()
            defer { coreLock.unlock() }
            return work()
        }
        var result: T?
        let done = DispatchSemaphore(value: 0)
        jobLock.lock()
        let exited = threadExited
        if !exited { threadJobs.append { result = work(); done.signal() } }
        jobLock.unlock()
        if exited { return work() }
        done.wait()
        return result!
    }

    // MARK: Save states

    /// Adds the current moment to the quick-rewind history. Emulation thread only, between frames.
    private func recordHistory() {
        guard let core, let state = serializedState(core) else { return }
        if usesHardwareRender { refreshHardwareSnapshot() }
        history.append(state, image: lastImage, frame: rewindFrame, fps: fps)
    }

    private func numberOnDisc(at index: UInt32) -> Int {
        let slot = Int(index)
        guard playlistDiscNumbers.count == discCount, playlistDiscNumbers.indices.contains(slot) else { return slot + 1 }
        return playlistDiscNumbers[slot]
    }

    /// The core changes media with its virtual tray open. Preserve the old disc on failure.
    func switchDisc() -> Bool {
        guard discCount > 1, let discs = LibretroHost.discs,
              let eject = discs.set_eject_state, let select = discs.set_image_index,
              let current = discs.get_image_index, let count = discs.get_num_images else { return false }
        let index: UInt32? = withCore {
            let previous = current(), total = count()
            guard total > 1, eject(true) else { return nil }
            let next = (previous + 1) % total
            guard select(next), eject(false) else {
                _ = select(previous)
                _ = eject(false)
                return nil
            }
            self.history.clear()
            return next
        }
        guard let index else { return false }
        discNumber = numberOnDisc(at: index)
        return true
    }

    func restart() {
        guard let core else { return }
        withCore {
            self.history.clear()
            core.reset()
        }
    }

    var threeDSCheatTitleID: UInt64? {
        guard let read = core?.threeDSGetTitleID else { return nil }
        let value = withCore { read() }
        return value == 0 ? nil : value
    }

    var dolphinCheatDisc: DolphinCheats.Disc? {
        guard let read = core?.dolphinGetDiscID else { return nil }
        return withCore {
            var id = [CChar](repeating: 0, count: 7)
            var revision: UInt16 = 0
            guard read(&id, &revision) else { return nil }
            return DolphinCheats.Disc(id: String(cString: id), revision: revision)
        }
    }

    func applyCheats(_ cheats: [GameCheat]) {
        guard let core, input.system.cheatDirectory != nil else { return }
        withCore { Self.installCheats(cheats, system: self.input.system, core: core) }
    }

    private static func installCheats(_ cheats: [GameCheat], system: GameSystem, core: LibretroCore) {
        if system.usesDolphinCheats {
            let words = cheats.filter(\.enabled).compactMap { DolphinCheats.words($0.code) }.flatMap { $0 }
            _ = words.withUnsafeBufferPointer { core.dolphinSetDirectCheats?($0.baseAddress, $0.count / 2) }
            return
        }
        if system == .psp {
            let words = cheats.filter(\.enabled).compactMap { PSPCheats.words($0.code) }.flatMap { $0 }
            _ = words.withUnsafeBufferPointer { core.pspSetDirectCheats?($0.baseAddress, $0.count / 2) }
            return
        }
        if system == .dreamcast {
            DreamcastMemoryCheat.install(cheats, in: core)
            return
        }
        core.cheatReset()
        var index: UInt32 = 0
        for cheat in cheats where cheat.enabled {
            guard let code = system.cheatCode(cheat.code) else { continue }
            let singles = [.nes, .snes, .genesis].contains(system) ? code.components(separatedBy: "+") : [code]
            for line in singles {
                line.withCString { core.cheatSet(index, true, $0) }
                index += 1
            }
        }
    }

    /// The most recent frame, for save thumbnails and the rewind timeline.
    var currentImage: CGImage? {
        if capturesVulkanOnDemand { return vulkanScreenshot(pausing: false) }
        guard usesDirectPS2Metal, let capture = core?.capturePS2Metal else { return lastImage }
        return withCore {
            var data = Data(count: 320 * 240 * 4)
            var width: UInt32 = 0, height: UInt32 = 0
            let ok = data.withUnsafeMutableBytes { capture($0.baseAddress, $0.count, &width, &height) }
            guard ok, width > 0, height > 0, width <= 320, height <= 240,
                  let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8, bitsPerPixel: 32,
                           bytesPerRow: Int(width) * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    // ARMSX2 serializes an eight-byte little-endian ZIP length followed by the archive.
    // A manual save already contains its own screenshot of the suspended machine.
    private func ps2StateThumbnail(_ state: Data) -> CGImage? {
        let header = MemoryLayout<UInt64>.size
        guard state.count > header else { return nil }
        let length = state.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
        guard length > 0, length <= UInt64(state.count - header),
              let archive = try? Archive(data: state.subdata(in: header..<(header + Int(length))), accessMode: .read),
              let entry = archive["Screenshot.png"], entry.type == .file, entry.uncompressedSize <= 4_194_304 else { return nil }
        var png = Data()
        do {
            try archive.extract(entry) { png.append($0) }
        } catch { return nil }
        return UIImage(data: png)?.cgImage
    }

    /// The whole machine state as the core serialises it.
    func saveState() -> Data? {
        guard let core else { return nil }
        return withCore { self.serializedState(core) }
    }

    /// Called between frames with exclusive access to the core.
    private func serializedState(_ core: LibretroCore) -> Data? {
        let size = core.serializeSize()
        guard size > 0 else { return nil }
        var state = Data(count: size)
        guard state.withUnsafeMutableBytes({ core.serialize($0.baseAddress, size) }) else { return nil }
        if let length = core.stateSize?(), length > 0, length <= UInt64(state.count) {
            return state.prefix(Int(length))
        }
        return core.kind.compactState(state)
    }

    @discardableResult
    func loadState(_ state: Data) -> Bool {
        restore(state, at: nil)
    }

    func rewind(to entry: RewindHistory.Entry) -> Bool {
        guard let state = entry.restoreData() else { return false }
        return restore(state, at: entry.frame)
    }

    private func restore(_ state: Data, at frame: Int?) -> Bool {
        guard let core else { return false }
        return withCore {
            guard state.withUnsafeBytes({ core.unserialize($0.baseAddress, $0.count) }) else { return false }
            self.audio.flush()
            if let frame { self.history.keep(through: frame) } else { self.history.clear() }
            self.rewindFrame = frame ?? 0
            self.lastHistoryFrame = self.rewindFrame
            return true
        }
    }

    @discardableResult
    func saveSlot(_ index: Int, kind: SaveSlot.Kind = .manual) -> SaveSlot? {
        guard let state = saveState() else { return nil }
        let image = usesDirectPS2Metal ? (ps2StateThumbnail(state) ?? currentImage) : currentImage
        return SaveStateStore.write(state, thumbnail: image, gameID: gameID, kind: kind, index: index)
    }

    @discardableResult
    func loadSlot(_ slot: SaveSlot) -> Bool {
        guard let state = SaveStateStore.read(slot) else { return false }
        return loadState(state)
    }

    func slots(kind: SaveSlot.Kind = .manual) -> [SaveSlot] {
        SaveStateStore.slots(for: gameID, kind: kind)
    }

    // MARK: Battery saves

    private func batteryData() -> Data? {
        guard let core else { return nil }
        let size = core.getMemorySize(0)
        guard size > 0, let pointer = core.getMemoryData(0) else { return nil }
        return Data(bytes: pointer, count: size)
    }

    private func restoreBatterySave() {
        guard let core, let saved = try? Data(contentsOf: SaveStateStore.batterySaveURL(for: gameID)) else { return }
        let size = core.getMemorySize(0)
        guard size > 0, let pointer = core.getMemoryData(0) else { return }
        saved.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: min(size, saved.count))
        lastBatterySave = saved
    }

    private func persistBatterySave() {
        guard let data = batteryData(), data != lastBatterySave else { return }
        // A cartridge that was never written is all 0xFF or all zero; nothing worth keeping.
        guard data.contains(where: { $0 != 0xFF }) && data.contains(where: { $0 != 0 }) else { return }
        try? data.write(to: SaveStateStore.batterySaveURL(for: gameID), options: .atomic)
        lastBatterySave = data
    }

    private func persistBatterySaveIfChanged() {
        coreLock.lock()
        persistBatterySave()
        coreLock.unlock()
    }
}
