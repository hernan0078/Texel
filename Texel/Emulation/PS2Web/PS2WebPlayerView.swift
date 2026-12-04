import SwiftUI
import WebKit

/// Runs one PlayStation 2 game in the WebAssembly core and reports how it is doing.
@Observable
final class PS2WebSession: NSObject, WKScriptMessageHandler {
    enum Phase: Equatable { case loading, running, failed(String) }

    private(set) var phase = Phase.loading
    /// Emulated frames per second as the core counts them; 60 is full speed.
    private(set) var measuredFPS = 0.0
    let input = GameInput()

    @ObservationIgnored private var server: PS2WebServer?
    private(set) var webView: WKWebView?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastSent = ""
    @ObservationIgnored private var paused = false

    private(set) var displayAspect: CGFloat = 4.0 / 3

    func start(disc: URL, aspect: CGFloat?) {
        displayAspect = aspect ?? 4.0 / 3
        guard let server = PS2WebServer(disc: disc) else {
            phase = .failed("The PlayStation 2 core isn't installed in this build.")
            return
        }
        self.server = server
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(self, name: "ps2")
        if aspect != nil {
            // SwiftUI letterboxes the web view. Fill it with the game canvas using the selected ratio.
            let resizeCanvas = "const canvas = document.getElementById('outputCanvas'); if (canvas) { canvas.style.width='100%'; canvas.style.height='100%'; }"
            configuration.userContentController.addUserScript(WKUserScript(source: resizeCanvas, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = true
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        // Buttons come from Texel's own pad, never from touches on the page.
        view.isUserInteractionEnabled = false
        webView = view
        input.system = .ps2
        // The server's listener needs a moment before it accepts the first request.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { view.load(URLRequest(url: server.pageURL)) }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.sendInput() }
        #if DEBUG
        runDebugHooks()
        #endif
    }

    /// Reads the pad once a frame and tells the page only when something changed.
    private func sendInput() {
        guard phase == .running, !paused, let webView else { return }
        input.poll()
        let axes = (0..<2).flatMap { stick in (0..<2).map { axis in Double(input.axis(stick: UInt32(stick), axis: UInt32(axis))) / 32767 } }
        let call = String(format: "texelPad(%u,%.2f,%.2f,%.2f,%.2f)", input.current & 0xFFFF, axes[0], axes[1], axes[2], axes[3])
        guard call != lastSent else { return }
        lastSent = call
        webView.evaluateJavaScript(call)
    }

    #if DEBUG
    /// Test hooks shared with the other players: `-snapshot` keeps Documents/snapshot.png current and
    /// `-inputScript 60:b,64:start*1` presses buttons at the given seconds.
    private func runDebugHooks() {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-snapshot") {
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
                guard let web = self?.webView else { return timer.invalidate() }
                web.takeSnapshot(with: nil) { image, _ in
                    guard let data = image?.pngData() else { return }
                    let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("snapshot.png")
                    try? data.write(to: file, options: .atomic)
                }
            }
        }
        guard let at = arguments.firstIndex(of: "-inputScript"), at + 1 < arguments.count else { return }
        let names: [String: RetroPad] = [
            "a": .a, "b": .b, "x": .x, "y": .y, "l": .l, "r": .r, "l2": .l2, "r2": .r2, "start": .start, "select": .select,
            "up": .up, "down": .down, "left": .left, "right": .right,
        ]
        for step in arguments[at + 1].split(separator: ",") {
            let parts = step.split(separator: ":").map(String.init)
            guard parts.count >= 2, let time = Double(parts[0]) else { continue }
            let press = parts[1].split(separator: "*").map(String.init)
            let hold = press.count > 1 ? Double(press[1]) ?? 0.4 : 0.4
            let bits = (press.first ?? "").split(separator: "+").compactMap { names[String($0)]?.bit }.reduce(0, |)
            DispatchQueue.main.asyncAfter(deadline: .now() + time) { [weak self] in
                self?.input.touchBits |= bits
                DispatchQueue.main.asyncAfter(deadline: .now() + hold) { self?.input.touchBits &= ~bits }
            }
        }
    }
    #endif

    func setPaused(_ value: Bool) {
        guard phase == .running, value != paused else { return }
        paused = value
        webView?.evaluateJavaScript("texelPad(0,0,0,0,0); texelPause(\(value))")
        lastSent = ""
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "ps2")
        webView?.loadHTMLString("", baseURL: nil)
        webView = nil
        server?.stop()
        server = nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if let error = body["error"] as? String {
            NSLog("texel-ps2web error: %@", error)
            if phase == .loading { phase = .failed(error) }
        }
        if body["started"] != nil { phase = .running }
        if let fps = body["fps"] as? Double {
            measuredFPS = fps
            #if DEBUG
            NSLog("texel-ps2web fps=%.1f speed=%.0f%%", fps, fps / 59.94 * 100)
            #endif
        }
    }
}

struct PS2WebScreen: View {
    var external = false
    let session: PS2WebSession

    var body: some View {
        let display = ExternalGameDisplay.shared
        let onTV = display.connected && display.webPS2 === session
        GameDisplaySurface(surface: external == onTV ? session.webView : nil)
    }
}

/// The player for PlayStation 2 games on the WebAssembly core. WebKit compiles the core's generated code,
/// which is several times faster than interpreting it; there are no save states on this core yet.
struct PS2WebPlayerView: View {
    let game: Game
    @Environment(LibraryStore.self) private var library
    @Environment(MusicLink.self) private var music
    @Environment(ControllerManager.self) private var pad
    @Environment(SystemControls.self) private var controls
    @Environment(ProStore.self) private var pro
    @Environment(SkinStore.self) private var skins
    @Environment(MappingStore.self) private var mappings
    @Environment(TouchLayoutStore.self) private var touchLayouts
    @Environment(\.dismiss) private var dismiss
    @State private var session = PS2WebSession()
    @State private var showMenu = false
    @AppStorage(FrameRate.showKey) private var showFrameRate = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var exitConfirmation = ExitConfirmation()
    @State private var screenshotStatus: String?
    @State private var showControlSettings = false
    @State private var showPreferences = false
    @State private var showMusicProviders = false
    @State private var showPauseSound = false
    @State private var menuIndex = 0
    @State private var menuHold: DispatchWorkItem?

    private enum MenuItem: Int, CaseIterable {
        case resume, musicSource, track, playback, brightness, sound, preferences, exit, touchControls, screenshot
    }

    private var showsTouchPad: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-forceTouchPad") { return true }
        #endif
        return !pad.isConnected
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            let style = skins.builtIn(for: game.system, isPro: pro.isPro)
            let overlay = skins.display(for: game.system) == .overlay
            GeometryReader { geo in
                BuiltInPlayArea(size: geo.size, system: game.system, style: style, input: session.input, showsPad: showsTouchPad,
                                displayAspect: session.displayAspect, overlayOpacity: overlay ? skins.opacity(for: game.system) : nil,
                                overlayLook: skins.overlayLook(for: game.system), overlayTint: skins.overlayTint(for: game.system),
                                layout: touchLayouts.layout(for: game, isPro: pro.isPro, overlay: overlay),
                                quickActions: skins.quickActions(for: game),
                                onQuickAction: { action in
                                    if action == .controls { showControlSettings = true } else if action == .menu { toggleMenu() }
                                },
                                menu: toggleMenu) { _ in screen }
                    .disabled(showMenu)
            }

            VStack {
                HStack {
                    if showFrameRate, session.measuredFPS > 0 { FrameRateBadge(fps: session.measuredFPS) }
                    Spacer()
                    if !showsTouchPad || (!style.usesButtonColors && !overlay) {
                        Button { toggleMenu() } label: {
                            Image(systemName: "line.3.horizontal")
                                .font(.system(size: 15, weight: .bold))
                                .frame(width: 40, height: 40)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Game menu")
                    }
                }
                .foregroundStyle(.white.opacity(0.85))
                Spacer()
            }
            .padding(.horizontal, 14).padding(.top, 6)

            switch session.phase {
            case .loading:
                GameLoadingView(game: game, status: "Reading the disc. This takes up to a minute.")
                    .ignoresSafeArea()
            case .failed(let message):
                GameProblemView(game: game, eyebrow: "COULDN’T START", message: message,
                                actions: [.init(title: "Back to library", systemImage: "chevron.backward", primary: true) { exit() }],
                                recordsReport: true)
            case .running:
                EmptyView()
            }

            if showMenu { menu }
            ExitConfirmationCard(confirmation: exitConfirmation, gameTitle: game.title, exit: exit)
        }
        .modifier(InGameControls(game: game, presented: $showControlSettings, supportsImports: false))
        .onChange(of: showMenu) { if !showMenu { exitConfirmation.dismiss() } }
        .sheet(isPresented: $showPreferences) { Group { GamePreferencesView(game: game) }.texelEnvironment() }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear(perform: begin)
        .recordsFrameRate(game: game.id, running: !showMenu && scenePhase == .active) { session.measuredFPS }
        .onDisappear(perform: end)
        .keepsScreenAwakeWhilePlaying()
    }

    private var screen: some View {
        PS2WebScreen(session: session)
            .aspectRatio(session.displayAspect, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var focusedMenuItem: MenuItem? {
        guard pad.isConnected, let item = MenuItem(rawValue: menuIndex) else { return nil }
        return item
    }

    private var menu: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea().onTapGesture { toggleMenu() }
            GeometryReader { geometry in
                let size = CGSize(width: max(1, geometry.size.width - 24), height: max(1, geometry.size.height - 20))
                let selected = focusedMenuItem
                GamePauseCard(title: game.title, game: game, availableSize: size, mixesGameAudio: false,
                              musicFocus: selected == .musicSource ? .source : selected == .track ? .track : selected == .playback ? .playback : nil,
                              musicProviders: $showMusicProviders, soundPresented: $showPauseSound,
                              brightnessFocused: selected == .brightness, shoulderBrightness: true, soundFocused: selected == .sound,
                              focusedAction: selected.flatMap { $0.rawValue > MenuItem.sound.rawValue ? $0.rawValue : nil }) {
                    row(.resume, "Resume", "play.fill")
                    HStack(spacing: 6) {
                        row(.preferences, "Game settings", "slider.horizontal.3")
                        row(.exit, "Exit game", "xmark")
                    }
                    .environment(\.pauseTiles, true)
                    if showsTouchPad { PauseLookPicker(system: game.system, supportsImports: false) }
                    row(.touchControls, "Touch controls", "gamecontroller")
                    row(.screenshot, "Save screenshot", "camera")
                    if let screenshotStatus { Text(screenshotStatus.localized).font(.caption) }
                    Text("Use the game's own memory card saves on this PlayStation 2 core.")
                        .font(.caption).foregroundStyle(.white.opacity(0.6)).multilineTextAlignment(.center).padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func row(_ item: MenuItem, _ title: String, _ symbol: String) -> some View {
        Button { activate(item) } label: {
            PauseActionLabel(title, symbol, primary: item == .resume, focused: focusedMenuItem == item, destructive: item == .exit)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pause.action.\(item)")
        .id(item.rawValue)
        .pauseTile()
    }

    private func activate(_ item: MenuItem) {
        switch item {
        case .resume: toggleMenu()
        case .musicSource: showMusicProviders = true
        case .track: MusicTransportControls.activateTrack(music, providers: $showMusicProviders)
        case .playback:
            if MusicTransportControls.canPlay(music) { music.togglePlayback() }
            else { showMusicProviders = true }
        case .brightness: break
        case .sound: showPauseSound = true
        case .touchControls: showControlSettings = true
        case .preferences: showPreferences = true
        case .screenshot:
            guard let web = session.webView else { return }
            Task {
                let image = try? await web.takeSnapshot(configuration: nil)
                screenshotStatus = await GameScreenshot.save(image)
            }
        case .exit: exit()
        }
    }

    private func toggleMenu() {
        if exitConfirmation.isShown { exitConfirmation.dismiss(); return }
        showMenu.toggle()
        menuIndex = 0
        screenshotStatus = nil
        pad.suppressNavigation = !showMenu
        session.setPaused(showMenu)
    }

    private func begin() {
        ExternalGameDisplay.shared.webPS2 = session
        library.markPlayed(game)
        session.input.mapping = mappings.active(for: game, isPro: pro.isPro)
        session.start(disc: library.fileURL(for: game), aspect: GamePreferences.read(game.id).aspect.ratio)
        pad.suppressNavigation = true
        pad.push("player") { command in
            guard showMenu, !showPreferences, !showControlSettings else { return }
            if exitConfirmation.isShown {
                if exitConfirmation.handle(command) { exit() }
                return
            }
            switch command {
            case .up: menuIndex = max(0, menuIndex - 1)
            case .down: menuIndex = min(MenuItem.allCases.count - 1, menuIndex + 1)
            case .right:
                switch focusedMenuItem {
                case .musicSource, .track: menuIndex = min(MenuItem.allCases.count - 1, menuIndex + 1)
                case .brightness: controls.nudgeBrightness(1.0 / 16)
                case .playback: music.next()
                default: break
                }
            case .left:
                switch focusedMenuItem {
                case .track: menuIndex = max(0, menuIndex - 1)
                case .brightness: controls.nudgeBrightness(-1.0 / 16)
                case .playback: music.previous()
                default: break
                }
            case .previousTab, .nextTab:
                guard !showMusicProviders, !showPauseSound else { return }
                controls.adjustPauseShoulder(command)
            // A controller's Exit asks first, so one stray press can't end the game.
            case .confirm where MenuItem(rawValue: menuIndex) == .exit: exitConfirmation.ask()
            case .confirm: if let item = MenuItem(rawValue: menuIndex) { activate(item) }
            case .back: toggleMenu()
            default: break
            }
        }
        // A short press of the controller's Menu button is the game's Start; holding it opens Texel's menu.
        pad.onRawMenu = { pressed in
            if showMenu {
                if pressed { toggleMenu() }
                return
            }
            if pressed {
                let hold = DispatchWorkItem {
                    menuHold = nil
                    toggleMenu()
                }
                menuHold = hold
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: hold)
            } else if let hold = menuHold {
                hold.cancel()
                menuHold = nil
                session.input.pulse(.start)
            }
        }
    }

    private func end() {
        if ExternalGameDisplay.shared.webPS2 === session { ExternalGameDisplay.shared.webPS2 = nil }
        session.stop()
        pad.onRawMenu = nil
        pad.pop("player")
        pad.suppressNavigation = false
    }

    private func exit() {
        dismiss()
    }
}
