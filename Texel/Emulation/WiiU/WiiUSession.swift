import Foundation
import GameController
import Observation
import QuartzCore
import UIKit

// Cemu's VPAD 0 is the GamePad. The four other seats map to fixed KPAD channels 0–3.
struct WiiUControllerSeats {
    private var players = [GCController?](repeating: nil, count: 5)
    private var applied: [GCController?]?

    var gamePad: GCExtendedGamepad? { players[0]?.extendedGamepad }

    mutating func update(_ controllers: [GCController?], touchPlayerOne: Bool) {
        let first = touchPlayerOne ? 1 : 0
        players = (0..<5).map { index in
            let physical = index - first
            return controllers.indices.contains(physical) ? controllers[physical] : nil
        }
    }

    mutating func apply(_ assign: (Int, GCController?) -> Void) {
        let changed = players.indices.filter { applied == nil || applied?[$0] !== players[$0] }
        // Release old handlers before reassigning a controller from one seat to another.
        for index in changed where applied?[index] != nil { assign(index, nil) }
        for index in changed where players[index] != nil || applied == nil { assign(index, players[index]) }
        applied = players
    }

    mutating func invalidate() { applied = nil }
}

/// Runs one Wii U title in the Cemu-based core. The core owns its own emulation, GPU and audio threads and
/// draws straight into a `CAMetalLayer`, so this class only starts and stops it, forwards input and
/// publishes state.
///
/// The App Store allows no JIT, so the PowerPC recompiler is switched off before the core starts and every
/// launch runs the interpreter.
@Observable
final class WiiUSession: GameSession {
    private(set) var phase: EmulatorSession.Phase = .idle
    private(set) var measuredFPS: Double = 0
    /// The Wii U's TV picture is 1280 × 720.
    let frameSize = CGSize(width: 1280, height: 720)
    /// Which CPU path the core chose, for diagnostics. Texel only ever asks for the interpreter.
    private(set) var cpuMode: CemuCore.CPUMode = .undecided
    @ObservationIgnored private var gamePadOnly = false

    func setGamePadOnly(_ enabled: Bool) {
        gamePadOnly = enabled
        if padRegistered { core?.setVisibleOutputs?(!enabled, true) }
    }

    @ObservationIgnored lazy var mainSurface: WiiUSurfaceView = {
        let view = WiiUSurfaceView()
        view.backgroundColor = .black
        view.isOpaque = true
        view.isUserInteractionEnabled = false
        view.onLayout = { [weak self] surface in
            guard let scale = surface.window?.screen.scale else { return }
            self?.attach(surface: surface, size: surface.bounds.size, scale: scale)
        }
        return view
    }()

    /// UIKit composites the last presented Metal frame. Capture only the game surface, even while the pause menu is open.
    @MainActor func screenshot() -> UIImage? {
        let view = gamePadOnly && padRegistered ? padSurface : mainSurface
        guard let screen = view.window?.screen, !view.bounds.isEmpty else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = screen.scale
        format.opaque = true
        var complete = false
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            complete = view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
        return complete ? image : nil
    }

    func setGameVolume(_ level: Double) {
        let scaled = Int32((min(1, max(0, level)) * 100).rounded())
        core?.setTVVolume(scaled)
        core?.setPadVolume(scaled)
    }

    /// Cemu borrows the view and its layer for the whole title, including when its output is hidden.
    @ObservationIgnored lazy var padSurface: WiiUPadSurfaceView = {
        let view = WiiUPadSurfaceView()
        view.backgroundColor = .black
        view.isOpaque = true
        view.accessibilityIdentifier = "wiiu.gamepad.screen"
        view.onLayout = { [weak self] surface in
            guard let scale = surface.window?.screen.scale else { return }
            self?.attachPad(size: surface.bounds.size, scale: scale)
        }
        view.onTouch = { [weak self] point, down in self?.padTouch(at: point, down: down) }
        return view
    }()

    @ObservationIgnored let input = GameInput()
    @ObservationIgnored private var seats = WiiUControllerSeats()
    @ObservationIgnored private var inputReady = false
    @ObservationIgnored private var suppressedButtons: UInt32 = 0

    /// True when the core can draw the GamePad's screen on a surface of its own, beside the TV picture.
    var supportsGamePadScreen: Bool { (try? CemuCore.shared())?.supportsGamePadScreen ?? false }

    @ObservationIgnored private var padMounted = false
    @ObservationIgnored private var padSize = CGSize.zero
    @ObservationIgnored private var padScale: CGFloat = 1
    @ObservationIgnored private var padRegistered = false
    @ObservationIgnored private var core: CemuCore?
    @ObservationIgnored private var pendingURL: URL?
    /// The game's language as a CafeConsoleLanguage number (`GameLanguage.console(.wiiu)`).
    @ObservationIgnored private var consoleLanguage: Int?
    /// Kept alive until the core has let go of its layer.
    @ObservationIgnored private var surface: UIView?
    @ObservationIgnored private var surfaceSize = CGSize.zero
    @ObservationIgnored private var surfaceScale: CGFloat = 1
    @ObservationIgnored private var booting = false
    @ObservationIgnored private var sentBits: UInt32 = 0
    @ObservationIgnored private var sentSticks = SIMD4<Float>(repeating: 0)
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var statsTimer: Timer?
    @ObservationIgnored private var secondsRunning = 0

    /// Initialising, booting and stopping block for a while, so they run here, one at a time.
    private static let queue = DispatchQueue(label: "texel.wiiu", qos: .userInitiated)
    static func finishWritesForSync() { queue.sync {} }
    private static var initialized = false

    /// Where the core keeps the emulated console's storage, saves, settings and shader cache.
    static var storageURL: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WiiU", isDirectory: true).appendingPathComponent("mlc", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The Wii U's four shared system fonts (Cemu's open replacements, SIL OFL). They ship compressed as
    /// `CemuFonts.aar` and are unpacked once into the emulated console's own font title, which the core reads before
    /// its built-in copy (`LoadSharedData` in Cemu's CafeSystem.cpp). The bundled CemuData keeps only the game profiles.
    private static func installSharedFonts() {
        let content = storageURL.appendingPathComponent("mlc01/sys/title/0005001b/10042400/content", isDirectory: true)
        let fonts = ["CafeCn.ttf", "CafeKr.ttf", "CafeStd.ttf", "CafeTw.ttf"]
        let fm = FileManager.default
        let present = fonts.allSatisfy { ((try? fm.attributesOfItem(atPath: content.appendingPathComponent($0).path))?[.size] as? Int ?? 0) > 0 }
        guard !present, BundledArchive.contains("CemuFonts") else { return }
        do { try BundledArchive.expand("CemuFonts", into: content) }
        catch { NSLog("texel-wiiu couldn't unpack the shared fonts: %@", error.localizedDescription) }
    }

    // MARK: Lifecycle

    func start(game: Game, fileURL: URL) {
        guard phase == .idle, pendingURL == nil else { return }
        do {
            let core = try CemuCore.shared()
            guard !core.cleanStartRequired() else {
                phase = .failed("The Wii U core needs Texel to be closed and reopened before it can start another game.")
                return
            }
            self.core = core
            consoleLanguage = GamePreferences.read(game.id).language(for: .wiiu)
                .flatMap { GameLanguage.console(.wiiu)?.value(for: $0) }.flatMap { Int($0) }
            pendingURL = fileURL
            bootIfReady()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Called by the screen view once it has a size, and again whenever that size changes.
    /// The core reads the surface size when a title starts, so the boot waits for the first call.
    func attach(surface view: UIView, size: CGSize, scale: CGFloat) {
        guard size.width >= 1, size.height >= 1 else { return }
        let changed = size != surfaceSize || scale != surfaceScale || view !== surface
        surface = view
        surfaceSize = size
        surfaceScale = scale
        if phase == .running || phase == .paused {
            if changed { core?.resizeRenderSurface(Int32(size.width), Int32(size.height), Double(scale), true) }
        } else {
            bootIfReady()
        }
    }

    /// Called by the GamePad screen view once it has a size, and whenever that size changes. The surface is
    /// registered once the title runs, and only resized after that.
    func attachPad(size: CGSize, scale: CGFloat) {
        guard size.width >= 1, size.height >= 1 else { return }
        let changed = size != padSize || scale != padScale
        padMounted = true
        padSize = size
        padScale = scale
        guard phase == .running || phase == .paused, let core else { return }
        if !padRegistered {
            registerPad(core)
        } else if changed {
            core.resizeRenderSurface(Int32(size.width), Int32(size.height), Double(scale), false)
        }
    }

    func detachPad() {
        padMounted = false
        guard padRegistered else { return }
        core?.setPadTouch?(0, 0, false)
        core?.releasePadRenderSurface?()
        padRegistered = false
    }

    /// The core normalizes these physical pixels against its registered GamePad surface.
    func padTouch(at point: CGPoint, down: Bool) {
        guard padRegistered, !down || phase == .running else { return }
        core?.setPadTouch?(Double(point.x * padScale), Double(point.y * padScale), down)
    }

    private func registerPad(_ core: CemuCore) {
        guard let register = core.registerPadRenderSurface else { return }
        register(Unmanaged.passUnretained(padSurface).toOpaque(), Int32(padSize.width), Int32(padSize.height), Double(padScale))
        core.ensurePadLayer?()
        core.setVisibleOutputs?(!gamePadOnly, true)
        padRegistered = true
    }

    func updatePlayers(_ controllers: [GCController?], touchPlayerOne: Bool) {
        seats.update(controllers, touchPlayerOne: touchPlayerOne)
        if inputReady, let core { applyPlayers(core) }
    }

    private func applyPlayers(_ core: CemuCore) {
        seats.apply { index, controller in
            let pointer = controller.map { Unmanaged.passUnretained($0).toOpaque() }
            if index == 0 { core.setGamePadController(pointer) }
            else { core.setProController(UInt32(index - 1), pointer) }
        }
    }

    private func clearPlayers() {
        guard inputReady, let core else { return }
        for channel in 0..<4 { core.setProController(UInt32(channel), nil) }
        core.setGamePadController(nil)
        core.setProControllersPaused(false)
        seats.invalidate()
        inputReady = false
    }

    private func bootIfReady() {
        guard let core, let url = pendingURL, let view = surface, !booting else { return }
        booting = true
        let storage = Self.storageURL.path
        let language = consoleLanguage
        Self.queue.async { [self] in
            if !Self.initialized {
                Self.installSharedFonts()

                // Read once, when the core initialises: off means the interpreter, whatever the process could do.
                core.setRecompilerEnabled(false)
                storage.withCString { core.initialize($0) }
                Self.initialized = true
            }
            core.setGraphicsAPI(2) // Metal
            // Games ask for the console language while they run, so setting it before each boot applies it to this game.
            if let language { core.setConsoleLanguage(language) }
            core.hideCoreOnScreenText()
            DispatchQueue.main.sync {
                if pendingURL == url {
                    inputReady = true
                    applyPlayers(core)
                }
                core.registerRenderSurface(Unmanaged.passUnretained(view).toOpaque(), Int32(surfaceSize.width), Int32(surfaceSize.height), Double(surfaceScale))
            }
            let status = url.path.withCString { core.bootTitle($0) }
            let mode = CemuCore.CPUMode(rawValue: core.cpuMode()) ?? .undecided
            let detail = core.cpuModeDetail().map { String(cString: $0) } ?? ""
            NSLog("texel-wiiu boot status=%d cpuMode=%d (%@) core says: %@", status, mode.rawValue, detail, core.status)
            DispatchQueue.main.async { [self] in
                booting = false
                guard pendingURL == url else { return }
                pendingURL = nil
                cpuMode = mode
                guard status == 0 else {
                    clearPlayers()
                    phase = .failed(CemuCore.describe(bootStatus: status))
                    return
                }
                phase = .running
                core.setMenuCapture(input.mapping != nil)
                core.refreshInputDevices()
                core.resizeRenderSurface(Int32(surfaceSize.width), Int32(surfaceSize.height), Double(surfaceScale), true)
                core.setOutputSources(false, false)
                if padMounted { registerPad(core) }
                startTimers()
            }
        }
    }

    func pause() {
        guard phase == .running, let core else { return }
        if padRegistered { core.setPadTouch?(0, 0, false) }
        core.releaseAllButtons()
        sentBits = 0
        sentSticks = .zero
        core.setProControllersPaused(true)
        core.pause()
        core.setMenuCapture(true)
        phase = .paused
    }

    func resume() {
        guard phase == .paused, let core else { return }
        let mapped = input.mapping != nil
        if mapped {
            input.poll(seats.gamePad)
            suppressedButtons = input.current
        }
        core.setProControllersPaused(false)
        core.setMenuCapture(mapped)
        core.resume()
        phase = .running
    }

    /// Stops the title. The core joins its threads on the work queue; the surface stays alive until it has.
    func stop() {
        stopTimers()
        clearPlayers()
        input.releaseAll()
        sentBits = 0
        sentSticks = .zero
        pendingURL = nil
        guard let core, phase == .running || phase == .paused || booting else {
            phase = .idle
            return
        }
        let view = surface
        let pad = padSurface
        detachPad()
        phase = .idle
        measuredFPS = 0
        Self.queue.async {
            core.setMenuCapture(false)
            core.shutdownTitle()
            NSLog("texel-wiiu stopped, core says: %@", core.status)
            DispatchQueue.main.async { _ = view; _ = pad }
        }
    }

    // MARK: Input and statistics

    private func startTimers() {
        let link = CADisplayLink(target: LinkTarget { [weak self] in self?.syncInput() }, selector: #selector(LinkTarget.tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.readStats() }
    }

    private func stopTimers() {
        displayLink?.invalidate()
        displayLink = nil
        statsTimer?.invalidate()
        statsTimer = nil
    }

    /// The on-screen pad and the keyboard set libretro-style bits on `input`; changes are forwarded to the
    /// core as GamePad button presses. With a custom profile, Texel also translates the physical pad.
    private func syncInput() {
        guard let core, phase == .running else { return }
        core.pollControllers()
        var bits = input.touchBits | input.keyBits
        var sticks = input.touchStickValues
        if input.mapping != nil {
            // Suppress Cemu's direct controller input during mapped play so each physical press arrives once.
            input.poll(seats.gamePad)
            suppressedButtons &= input.current
            bits = input.current & ~suppressedButtons
            sticks = SIMD4(Float(input.axis(stick: 0, axis: 0)), Float(input.axis(stick: 0, axis: 1)),
                           Float(input.axis(stick: 1, axis: 0)), Float(input.axis(stick: 1, axis: 1))) / 32767
        }
        let changed = bits ^ sentBits
        for (pad, button) in Self.buttonMap where changed & pad.bit != 0 {
            core.setButtonState(button.rawValue, bits & pad.bit != 0)
        }
        sentBits = bits
        for (index, stick) in [CemuCore.Stick.left, .right].enumerated() {
            let axis = index * 2
            if sticks[axis] != sentSticks[axis] || sticks[axis + 1] != sentSticks[axis + 1] {
                // Touch coordinates point down. The Cemu bridge's vertical axis points up.
                core.setStickAxis(stick.rawValue, sticks[axis], -sticks[axis + 1])
            }
        }
        sentSticks = sticks
    }

    private static let buttonMap: [(RetroPad, CemuCore.Button)] = [
        (.a, .a), (.b, .b), (.x, .x), (.y, .y), (.l, .l), (.r, .r), (.l2, .zl), (.r2, .zr), (.start, .plus), (.select, .minus),
        (.l3, .stickL), (.r3, .stickR),
        (.up, .up), (.down, .down), (.left, .left), (.right, .right),
    ]

    private func readStats() {
        guard let core, phase == .running else { return }
        measuredFPS = core.framesPerSecond()
        secondsRunning += 1
        #if DEBUG
        NSLog("texel-wiiu t=%ds fps=%.1f running=%d", secondsRunning, measuredFPS, core.isTitleRunning() ? 1 : 0)
        #endif
    }
}

/// `CADisplayLink` retains its target, so the session hands it this small object instead of itself.
private final class LinkTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func tick() { action() }
}
