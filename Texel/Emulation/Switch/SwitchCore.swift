import Darwin
import Foundation
import QuartzCore
#if DEBUG
import ImageIO
import UniformTypeIdentifiers
#endif

/// The name Switch games greet the player with (Settings › Player name). The engine writes it into its saved profile
/// at every game start (MeloNX patch 0024); the profile's user id, which saves are filed under, stays the same.
enum SwitchPlayerName {
    static let key = "switchPlayerName"
    /// A Switch nickname holds 10 characters; the engine stores at most 32 bytes of UTF-8.
    static let limit = 10
    static let fallback = "Player"

    /// For the text field while typing: one line, no control characters, at most 10 characters.
    static func limited(_ text: String) -> String {
        let line = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        return String(String(String.UnicodeScalarView(line)).prefix(limit))
    }

    /// What the engine gets: trimmed, at most 10 characters and 32 bytes. Empty means "use the fallback".
    static func clean(_ text: String) -> String {
        var name = limited(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while name.utf8.count > 32 { name.removeLast() }
        return name.trimmingCharacters(in: .whitespaces)
    }

    static func current(_ defaults: UserDefaults = .standard) -> String {
        let name = clean(defaults.string(forKey: key) ?? "")
        return name.isEmpty ? fallback : name
    }
}

/// The controller a Switch game is told is connected (the game's "Switch controller" setting). No choice is
/// Automatic: a Pro Controller, or handheld for the few games that refuse one (Pokémon: Let's Go).
enum SwitchController: String, Codable, CaseIterable, Identifiable {
    case pro, handheld, pair

    var id: Self { self }

    var title: String {
        switch self {
        case .pro: "Pro Controller"
        case .handheld: "Handheld"
        case .pair: "Joy-Con pair"
        }
    }

    var detail: String {
        switch self {
        case .pro: "What most games expect."
        case .handheld: "The Switch held in your hands, like a Switch Lite."
        case .pair: "Two Joy-Con used as one controller."
        }
    }

    static let automaticDetail = "A Pro Controller, or Handheld for games that refuse one."
}

/// The render thread publishes an owned image. If UIKit is busy, only the newest frame is kept.
private final class SwitchFrameImages: @unchecked Sendable {
    private let lock = NSLock()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var pending: (CGImage, CGAffineTransform)?

    func receive(_ pixels: UnsafePointer<UInt8>, width: Int32, height: Int32, flags: Int32) {
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { return }
        let stride = Int(width) * 4
        let data = Data(bytes: pixels, count: stride * Int(height))
        let bgra = flags & 1 != 0
        let order: CGBitmapInfo = bgra ? .byteOrder32Little : .byteOrder32Big
        let alpha: CGImageAlphaInfo = bgra ? .noneSkipFirst : .noneSkipLast
        let info = CGBitmapInfo(rawValue: order.rawValue | alpha.rawValue)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: stride, space: colorSpace, bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        let transform = CGAffineTransform(scaleX: flags & 2 == 0 ? 1 : -1, y: flags & 4 == 0 ? 1 : -1)
        lock.withLock { pending = (image, transform) }
    }

    @MainActor func present(on layer: CALayer) {
        let frame = lock.withLock { let frame = pending; pending = nil; return frame }
        guard let (image, transform) = frame else { return }
        #if DEBUG
        saveShot(image)
        #endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = image
        layer.setAffineTransform(transform)
        CATransaction.commit()
    }

    #if DEBUG
    /// Test hook: `-switchShots` saves the displayed guest picture every 5 s to tmp/switch-shots for device checks.
    private static let shotsDirectory: URL? = {
        guard ProcessInfo.processInfo.arguments.contains("-switchShots") else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("switch-shots", isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    private var lastShot: TimeInterval = 0
    private var shotIndex = 0

    @MainActor private func saveShot(_ image: CGImage) {
        guard let directory = Self.shotsDirectory else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastShot >= 5 else { return }
        lastShot = now
        shotIndex += 1
        let url = directory.appendingPathComponent(String(format: "%04d.jpg", shotIndex))
        DispatchQueue.global(qos: .utility).async {
            guard let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { return }
            CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
            CGImageDestinationFinalize(output)
        }
    }
    #endif
}

/// The core is compiled ahead of time with its guest CPU interpreter statically linked.
final class SwitchCore: @unchecked Sendable {
    typealias ErrorHandler = @convention(c) (UnsafePointer<CChar>?) -> Void
    typealias FrameHandler = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int32, Int32, Int32) -> Void
    typealias Run = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>,
                                      UnsafeMutableRawPointer, Int32, Int32, UnsafeMutableRawPointer?, UInt64,
                                      UnsafeMutableRawPointer, FrameHandler, ErrorHandler) -> Int32
    private static var path: String { (Bundle.main.privateFrameworksPath ?? "") + "/TexelSwitch.framework/TexelSwitch" }
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: path) }
    /// Whether the bundled engine reads Texel's per-game render scale and language (MeloNX patch 0015,
    /// TEXEL_SWITCH_RES_SCALE / TEXEL_SWITCH_LANGUAGE). The engine in 1.0.2 is the 27 Nov build (C10044D8), which
    /// doesn't, so those two rows stay hidden on Switch games until a newer engine ships.
    static let engineReadsTexelSettings = false
    static let shared = Result { try SwitchCore() }
    static let dataDirectory = URL.applicationSupportDirectory.appending(path: "Switch", directoryHint: .isDirectory)
    static var keysURL: URL { dataDirectory.appending(path: "system/prod.keys") }

    let prepare: @convention(c) () -> Int32
    let run: Run
    let stop: @convention(c) () -> Void
    let pause: @convention(c) (Int32) -> Void
    let frames: @convention(c) () -> Int64
    let input: @convention(c) (Int64, Int32, Int32, Int32, Int32) -> Void
    /// Fingers on the guest's touch screen, as x, y pairs in its 1280x720 picture (MeloNX patch 0017). Nil in engines
    /// built before it, such as the 27 Nov engine (C10044D8).
    let touch: (@convention(c) (Int32, UnsafePointer<Int32>?) -> Void)?
    /// Registers Texel's text box for games that ask for text, and answers it (patch 0017). Without them the engine
    /// fills in its default text, or (before 0017) crashes on the in-game keyboard.
    let keyboardHandler: (@convention(c) (KeyboardCallback?) -> Void)?
    let keyboardReply: (@convention(c) (UnsafePointer<CChar>?, Int32) -> Void)?
    /// Game volume, 0...1 (patch 0017). Older engines always play at full volume.
    let volume: (@convention(c) (Float) -> Void)?
    typealias KeyboardCallback = @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
                                                 UnsafePointer<CChar>?, Int32, Int32, Int32) -> Void

    private init() throws {
        guard let image = dlopen(Self.path, RTLD_NOW | RTLD_LOCAL) else {
            throw CocoaError(.executableLoad)
        }
        func symbol<T>(_ name: String) throws -> T {
            guard let address = dlsym(image, name) else { throw CocoaError(.executableLink) }
            return unsafeBitCast(address, to: T.self)
        }
        prepare = try symbol("texel_switch_prepare")
        run = try symbol("texel_switch_run_with_display")
        stop = try symbol("texel_switch_stop")
        pause = try symbol("texel_switch_pause")
        frames = try symbol("texel_switch_frames")
        input = try symbol("texel_switch_input")
        func optional<T>(_ name: String) -> T? { dlsym(image, name).map { unsafeBitCast($0, to: T.self) } }
        touch = optional("texel_switch_touch")
        keyboardHandler = optional("texel_switch_keyboard_handler")
        keyboardReply = optional("texel_switch_keyboard_reply")
        volume = optional("texel_switch_volume")
    }

    static func importKeys(_ url: URL, to destination: URL = SwitchCore.keysURL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let limit = 2 * 1024 * 1024
        guard let data = try reader.read(upToCount: limit + 1), data.count <= limit,
              let contents = String(data: data, encoding: .utf8),
              contents.split(whereSeparator: \.isNewline).contains(where: { line in
                  let pair = line.split(separator: "=", maxSplits: 1)
                  guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces) == "header_key" else { return false }
                  let hex = pair[1].trimmingCharacters(in: .whitespaces)
                  return hex.utf8.count == 64 && hex.allSatisfy(\.isHexDigit)
              }) else { throw CocoaError(.fileReadCorruptFile) }
        let files = FileManager.default
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Publish only a fully written, backup-excluded file. A failed replacement keeps the existing keys.
        var staged = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: staged) }
        try data.write(to: staged, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try staged.setResourceValues(values)
        guard rename(staged.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}

private let switchButtons: [RetroPad] = [.a, .b, .x, .y, .l3, .r3, .l, .r, .l2, .r2, .start, .select, .left, .up, .right, .down]

/// A game asking for text: the Switch's software keyboard, shown as Texel's own text box.
struct SwitchKeyboardRequest: Identifiable, Equatable {
    enum Kind { case full, inline }
    let id = UUID()
    let kind: Kind
    let header: String
    let subtitle: String
    let guide: String
    let initial: String
    let minLength: Int
    let maxLength: Int
    let numeric: Bool
}

@MainActor @Observable
final class SwitchSession {
    let input = GameInput()
    /// The game's open text request, if any.
    private(set) var keyboard: SwitchKeyboardRequest?
    /// The newest request's id, until it is answered or the game closes it (it may still be waiting to show).
    @ObservationIgnored fileprivate var pendingKeyboard: UUID?
    /// When the last text box closed.
    @ObservationIgnored fileprivate var lastKeyboardAnswer: TimeInterval = 0
    /// The running session, for the engine's keyboard callback (a C function without context).
    nonisolated(unsafe) private static weak var current: SwitchSession?
    private(set) var error: String?
    private(set) var rendering = false
    private(set) var finished = false
    /// Frames the game showed per second, measured once a second while it runs.
    private(set) var measuredFPS: Double = 0
    @ObservationIgnored private var frameRateMark: (time: TimeInterval, frames: Int64)?
    private var core: SwitchCore?
    private var timer: Timer?
    private var started = false
    private var stopped = false
    private var paused = false
    private let frameImages = SwitchFrameImages()
    private weak var imageLayer: CALayer?
    /// `-switchStats` logs guest presentations per second every 5 s (device measurements; off by default).
    private let logsStats = ProcessInfo.processInfo.arguments.contains("-switchStats")
    private var statsMark: (time: TimeInterval, frames: Int64)?
    #if DEBUG
    /// Test hook: `-switchScript "40:a:0.2,48:right:3"` holds each button (a, b, x, y, l, r, zl, zr, plus, minus, left,
    /// up, right, down), stick direction (ls-left, ls-up, ls-right, ls-down, rs-left, …) or screen touch
    /// (tap/640/360, in the guest's 1280x720 picture) for the given seconds, starting the given seconds after the
    /// first guest frame.
    private enum ScriptAction { case button(Int64), stick(Int, Int, Int32), tap(Int32, Int32), drag(Int32, Int32, Int32, Int32) }
    private var script: [(start: Double, end: Double, action: ScriptAction)] = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "-switchScript"), at + 1 < arguments.count else { return [] }
        return SwitchSession.parseScript(arguments[at + 1], offset: 0)
    }()

    private static func parseScript(_ text: String, offset: Double) -> [(start: Double, end: Double, action: ScriptAction)] {
        let names = ["a": 0, "b": 1, "x": 2, "y": 3, "l": 6, "r": 7, "zl": 8, "zr": 9, "plus": 10, "minus": 11,
                     "left": 12, "up": 13, "right": 14, "down": 15]
        let directions: [String: (axis: Int, value: Int32)] = ["left": (0, -32767), "right": (0, 32767),
                                                               "up": (1, 32767), "down": (1, -32767)]
        return text.split(separator: ",").compactMap { step in
            let parts = step.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").map(String.init)
            guard parts.count == 3, let time = Double(parts[0]), let hold = Double(parts[2]) else { return nil }
            let start = time + offset
            let name = parts[1]
            if let index = names[name] { return (start, start + hold, .button(Int64(1) << index)) }
            if name.hasPrefix("drag/") {
                // drag/x1/y1/x2/y2: a finger moving from the first point to the second over the step's time.
                let v = name.split(separator: "/").dropFirst().compactMap { Int32($0) }
                return v.count == 4 ? (start, start + hold, .drag(v[0], v[1], v[2], v[3])) : nil
            }
            if name.hasPrefix("tap/") {
                let xy = name.split(separator: "/").dropFirst().compactMap { Int32($0) }
                return xy.count == 2 ? (start, start + hold, .tap(xy[0], xy[1])) : nil
            }
            let stickParts = name.split(separator: "-").map(String.init)
            guard stickParts.count == 2, let stick = ["ls": 0, "rs": 1][stickParts[0]],
                  let direction = directions[stickParts[1]] else { return nil }
            return (start, start + hold, .stick(stick, direction.axis, direction.value))
        }
    }

    /// Test hook: `-switchLive` also takes steps while the game runs. Each time tmp/switch-live.txt changes (pushed
    /// with `devicectl device copy to`), its steps are added with their times counted from that moment.
    private let liveScript = ProcessInfo.processInfo.arguments.contains("-switchLive")
    private var liveStamp: Date?
    private var liveChecked: TimeInterval = 0

    private func loadLiveSteps(elapsed: Double) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("switch-live.txt")
        guard let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return }
        guard let last = liveStamp else { liveStamp = stamp; return } // a file left from an earlier session is skipped
        guard stamp != last, let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        liveStamp = stamp
        script.removeAll { $0.end < elapsed }
        let steps = SwitchSession.parseScript(text, offset: elapsed)
        script.append(contentsOf: steps)
        NSLog("Texel Switch live script: %d steps at %.1f s", steps.count, elapsed)
    }
    private var scriptTouching = false
    private var firstFrameTime: TimeInterval?
    #endif

    /// TEXEL_SWITCH_CONTROLLER as the app was launched with it, before any game set its own.
    private static let launchController = ProcessInfo.processInfo.environment["TEXEL_SWITCH_CONTROLLER"]

    /// Set from the core's error callback, which can't carry context.
    nonisolated(unsafe) static var needsUpdate = false
    /// The engine asked for a firmware archive (system fonts, time zones) that isn't installed.
    nonisolated(unsafe) static var needsFirmware = false
    /// The game file failed its signature check (damaged, incomplete or changed after it was dumped).
    nonisolated(unsafe) static var damagedFile = false
    nonisolated(unsafe) static var lastError: String?
    /// The core's own description of the last failure, shown under Details on the error screen.
    private(set) var errorDetails: String?
    /// The base package can't start without its update (a sparse eShop package).
    private(set) var missingUpdate = false

    /// Keeps the core's error text and appends it to Switch/Logs/errors.log, so a failure the player reports
    /// can be read back from the device afterwards.
    nonisolated static func record(_ text: String) {
        lastError = String(text.prefix(4000))
        let log = SwitchCore.dataDirectory.appending(path: "Logs/errors.log")
        let entry = "\(Date().formatted(.iso8601)) \(text)\n\n"
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: log) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            try? Data(entry.utf8).write(to: log)
        }
    }

    func start(game: URL, layer: CAMetalLayer, imageLayer: CALayer, renderScale: String = "1", language: String? = nil,
               controller: SwitchController? = nil) {
        guard !started, !stopped, !layer.bounds.isEmpty else { return }
        started = true
        Self.needsUpdate = false
        Self.needsFirmware = false
        Self.damagedFile = false
        Self.lastError = nil
        errorDetails = nil
        missingUpdate = false
        self.imageLayer = imageLayer
        imageLayer.contents = nil
        do {
            let core = try SwitchCore.shared.get()
            guard core.prepare() != 0 else {
                self.error = "The previous Switch game is still closing. Try again in a moment."
                return
            }
            self.core = core
            Self.current = self
            core.keyboardHandler?(SwitchSession.keyboardCallback)
            // Texel's game volume (the `-gameLevel` test argument overrides it through the arguments domain).
            core.volume?(Float(UserDefaults.standard.object(forKey: "gameLevel") as? Double ?? 1))
            // Show every game through Core Animation frame images (MeloNX patch 0015's switch). The swapchain path
            // shows stale or black frames on MoltenVK: players saw the picture jump or freeze until they rotated
            // the phone. Shovel Knight and Hollow Knight used frame images already.
            // (A value already in the environment wins, so a test launch can pass 0 to measure the other path.)
            setenv("TEXEL_SWITCH_FRAME_IMAGES", "1", 0)
            let size = layer.drawableSize
            let width = Int32(max(1, size.width)), height = Int32(max(1, size.height))
            let vulkan = (Bundle.main.privateFrameworksPath ?? "") + "/MoltenVK.framework/MoltenVK"
            // The performance profile's render scale; the engine reads it once at startup (MeloNX patch 0015).
            setenv("TEXEL_SWITCH_RES_SCALE", renderScale, 1)
            // The game language, a Ryujinx SystemLanguage name (`GameLanguage.console(.nintendoSwitch)`); read once at
            // startup. Unset, the engine keeps its own default.
            if let language { setenv("TEXEL_SWITCH_LANGUAGE", language, 1) } else { unsetenv("TEXEL_SWITCH_LANGUAGE") }
            // The game's "Switch controller" setting; unset is Automatic (MeloNX patch 0025).
            // A value given when the app was launched (device tests) stands in for Automatic.
            if let controller = controller?.rawValue ?? Self.launchController {
                setenv("TEXEL_SWITCH_CONTROLLER", controller, 1)
            } else {
                unsetenv("TEXEL_SWITCH_CONTROLLER")
            }
            // The player's name, read by the engine at every game start.
            setenv("TEXEL_SWITCH_PLAYER_NAME", SwitchPlayerName.current(), 1)
            // Keep the view's layer alive until the renderer has released its swapchain.
            DispatchQueue.global(qos: .userInitiated).async { [self, layer, frameImages] in
                #if targetEnvironment(simulator)
                // The simulator has 16 fragment samplers and lacks dynamic vertex strides.
                // MoltenVK and MeloNX read their respective settings at renderer startup.
                let overrides = ["MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "MVK_SUPPORTS_EXT_DYN_STATE"]
                let previous = overrides.map { name in getenv(name).map { String(cString: $0) } }
                for name in overrides { setenv(name, "0", 1) }
                defer {
                    for (name, value) in zip(overrides, previous) {
                        if let value { setenv(name, value, 1) } else { unsetenv(name) }
                    }
                }
                #endif
                let result = core.run(game.path, SwitchCore.dataDirectory.path, vulkan,
                                      Unmanaged.passUnretained(layer).toOpaque(), width, height,
                                      nil, 0,
                                      Unmanaged.passUnretained(frameImages).toOpaque(), { context, pixels, width, height, flags in
                    guard let context, let pixels else { return }
                    Unmanaged<SwitchFrameImages>.fromOpaque(context).takeUnretainedValue()
                        .receive(pixels, width: width, height: height, flags: flags)
                }) { message in
                    guard let message else { return }
                    let text = String(cString: message)
                    NSLog("Texel Switch: %@", text)
                    // LibHac 2002-4604: the program's sparse section is missing, so the base package needs its update.
                    if text.contains("2002-4604") { SwitchSession.needsUpdate = true }
                    // Ryujinx names a missing firmware archive "… system title not found!" (shared fonts and others).
                    if text.contains("system title not found") { SwitchSession.needsFirmware = true }
                    // LibHac 2002-4644 and its neighbours: the file fails the console's own signature or hash checks.
                    if text.contains("SignatureVerificationFailed") || text.contains("2002-4644") { SwitchSession.damagedFile = true }
                    SwitchSession.record(text)
                }
                withExtendedLifetime((layer, frameImages)) {}
                Task { @MainActor in
                    timer?.invalidate()
                    timer = nil
                    if result == 0 && !stopped { finished = true }
                    if result != 0 && !stopped {
                        error = result == -2
                            ? "iOS couldn’t allocate enough memory for this game. Reopen Texel and try again."
                            : SwitchSession.damagedFile
                            ? "This game file didn’t pass the Switch’s own checks: it’s incomplete, damaged or was changed after it was dumped. Copy it again, or dump it again from your Switch.".localized
                            : SwitchSession.needsFirmware
                            ? "This game needs Switch firmware (system fonts and data). Add the firmware from your own Switch in Settings › System files, then try again.".localized
                            : SwitchSession.needsUpdate
                            ? "This game needs its update to start. Add the update .nsp the same way you added the game; Texel attaches it to this game."
                            : "The game stopped unexpectedly. Try again. If it keeps happening, check that the game file is complete and that your prod.keys come from a console updated at least as recently as the game."
                        errorDetails = Self.lastError
                        missingUpdate = Self.needsUpdate
                    }
                }
            }
            let inputTimer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.poll() }
            }
            RunLoop.main.add(inputTimer, forMode: .common)
            timer = inputTimer
        } catch { self.error = error.localizedDescription }
    }

    private func logStats(_ frames: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let mark = statsMark else { statsMark = (now, frames); return }
        guard now - mark.time >= 5 else { return }
        let rate = Double(frames - mark.frames) / (now - mark.time)
        NSLog("Texel Switch stats: %.2f presentations/s over %.1f s, %lld total", rate, now - mark.time, frames)
        statsMark = (now, frames)
    }

    private func measureFrameRate(_ frames: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let mark = frameRateMark else { frameRateMark = (now, frames); return }
        guard now - mark.time >= 1 else { return }
        measuredFPS = Double(frames - mark.frames) / (now - mark.time)
        frameRateMark = (now, frames)
    }

    private func poll() {
        guard let core, !stopped else { return }
        if !rendering && core.frames() > 0 { rendering = true }
        if logsStats { logStats(core.frames()) }
        if let imageLayer { frameImages.present(on: imageLayer) }
        if paused { frameRateMark = nil; return }
        measureFrameRate(core.frames())
        input.poll(includeMenu: true)
        var mask: Int64 = 0
        for (index, button) in switchButtons.enumerated() where input.current & button.bit != 0 {
            mask |= 1 << index
        }
        var axes = [Int32(input.axis(stick: 0, axis: 0)), -Int32(input.axis(stick: 0, axis: 1)),
                    Int32(input.axis(stick: 1, axis: 0)), -Int32(input.axis(stick: 1, axis: 1))]
        #if DEBUG
        if !script.isEmpty || liveScript, core.frames() > 0 {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = now - (firstFrameTime ?? now)
            if firstFrameTime == nil { firstFrameTime = now }
            if liveScript, now - liveChecked >= 0.25 {
                liveChecked = now
                loadLiveSteps(elapsed: elapsed)
            }
            var tap: (Int32, Int32)?
            for step in script where elapsed >= step.start && elapsed < step.end {
                switch step.action {
                case .button(let bit): mask |= bit
                case .stick(let stick, let axis, let value): axes[stick * 2 + axis] = value
                case .tap(let x, let y): tap = (x, y)
                case .drag(let x1, let y1, let x2, let y2):
                    let t = (elapsed - step.start) / max(0.001, step.end - step.start)
                    tap = (x1 + Int32(Double(x2 - x1) * t), y1 + Int32(Double(y2 - y1) * t))
                }
            }
            if let tap {
                let point = [tap.0, tap.1]
                point.withUnsafeBufferPointer { core.touch?(1, $0.baseAddress) }
                scriptTouching = true
            } else if scriptTouching {
                core.touch?(0, nil)
                scriptTouching = false
            }
        }
        #endif
        core.input(mask, axes[0], axes[1], axes[2], axes[3])
    }

    /// The engine's keyboard callback: kind 0 is the full-screen keyboard (the game waits for the answer), 1 an
    /// in-game text field taking text, 2 that field closing by itself.
    private static let keyboardCallback: SwitchCore.KeyboardCallback = { kind, header, subtitle, guide, initial, minimum, maximum, mode in
        let text = { (pointer: UnsafePointer<CChar>?) in pointer.map { String(cString: $0) } ?? "" }
        let strings = (text(header), text(subtitle), text(guide), text(initial))
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let session = SwitchSession.current else { return }
                if kind == 2 {
                    session.pendingKeyboard = nil
                    if session.keyboard?.kind == .inline {
                        session.keyboard = nil
                        session.lastKeyboardAnswer = ProcessInfo.processInfo.systemUptime
                    }
                    return
                }
                let request = SwitchKeyboardRequest(
                    kind: kind == 0 ? .full : .inline, header: strings.0, subtitle: strings.1, guide: strings.2,
                    initial: strings.3, minLength: Int(max(0, minimum)), maxLength: Int(max(0, maximum)), numeric: mode == 1)
                // A request that arrives while the previous alert is still closing waits for it: SwiftUI doesn't
                // present an alert again until the old one has gone.
                let wait = max(0, 0.7 - (ProcessInfo.processInfo.systemUptime - session.lastKeyboardAnswer))
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    MainActor.assumeIsolated {
                        guard SwitchSession.current === session, !session.stopped,
                              session.pendingKeyboard == request.id else { return }
                        session.keyboard = request
                    }
                }
                session.pendingKeyboard = request.id
                #if DEBUG
                NSLog("Texel Switch: text box opened (%@, max %ld)", kind == 0 ? "full" : "inline", request.maxLength)
                // Test hook `-switchKeyboardAnswer "Name"`: answers the text box with that text after 2 s.
                let arguments = ProcessInfo.processInfo.arguments
                if let at = arguments.firstIndex(of: "-switchKeyboardAnswer"), at + 1 < arguments.count {
                    let answer = arguments[at + 1]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        MainActor.assumeIsolated {
                            if session.pendingKeyboard == request.id {
                                session.keyboard = request
                                session.answerKeyboard(answer, accepted: true)
                            }
                        }
                    }
                }
                #endif
            }
        }
    }

    #if DEBUG
    /// Test hook `-switchKeyboardTest`: calls the engine's keyboard callback as a game asking for a name would.
    func testKeyboardRequest() {
        "Name your island".withCString { header in
            "Island name".withCString { guide in
                "Texel".withCString { initial in
                    Self.keyboardCallback(0, header, nil, guide, initial, 1, 10, 0)
                }
            }
        }
    }
    #endif

    /// The player's answer to `keyboard`.
    func answerKeyboard(_ text: String, accepted: Bool) {
        guard let request = keyboard else { return }
        keyboard = nil
        pendingKeyboard = nil
        lastKeyboardAnswer = ProcessInfo.processInfo.systemUptime
        var value = text
        if request.maxLength > 0 { value = String(value.prefix(request.maxLength)) }
        NSLog("Texel Switch: text box answered (%@, %ld characters)", accepted ? "OK" : "Cancel", value.count)
        value.withCString { core?.keyboardReply?($0, accepted ? 1 : 0) }
    }

    /// Texel's game volume changed (quick panel or pause menu).
    func setVolume(_ level: Double) { core?.volume?(Float(level)) }

    /// Whether the engine takes touches on the game picture.
    var takesTouches: Bool { core?.touch != nil }

    /// The fingers on the game picture now, in 0...1 across it.
    func touch(_ points: [CGPoint]) {
        guard let touch = core?.touch, !stopped, !paused else { return }
        var values: [Int32] = []
        for point in points.prefix(10) {
            values.append(Int32((min(1, max(0, point.x)) * 1279).rounded()))
            values.append(Int32((min(1, max(0, point.y)) * 719).rounded()))
        }
        values.withUnsafeBufferPointer { touch(Int32(points.prefix(10).count), $0.baseAddress) }
    }

    func pause(_ value: Bool) {
        paused = value
        core?.pause(value ? 1 : 0)
        if value { core?.input(0, 0, 0, 0, 0); core?.touch?(0, nil) }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        timer?.invalidate()
        timer = nil
        keyboard = nil
        core?.stop()
        if Self.current === self { Self.current = nil }
    }
}
