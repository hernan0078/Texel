import Metal
import SwiftUI
import UniformTypeIdentifiers

private final class SwitchSurface: UIView {
    // MoltenVK configures its swapchain on the render thread. Give it a layer
    // of its own so UIKit retains control of the view's backing layer.
    private let metal = CAMetalLayer()
    let imageLayer = CALayer()
    var ready: ((CAMetalLayer) -> Void)?
    /// Fingers on the picture, in 0...1 across it, sent to the guest's touch screen. Nil: touches aren't taken.
    var onTouches: (([CGPoint]) -> Void)? {
        didSet {
            isUserInteractionEnabled = onTouches != nil
            isMultipleTouchEnabled = true
            if onTouches == nil { fingers.removeAll() }
        }
    }
    private var fingers: [UITouch] = []

    private func sendFingers() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        onTouches?(fingers.map { touch in
            let point = touch.location(in: self)
            return CGPoint(x: point.x / bounds.width, y: point.y / bounds.height)
        })
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingers += touches.sorted { $0.timestamp < $1.timestamp }.filter { !fingers.contains($0) }
        sendFingers()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { sendFingers() }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingers.removeAll { touches.contains($0) }
        sendFingers()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil, !fingers.isEmpty { fingers.removeAll(); sendFingers() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let window, bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if metal.superlayer == nil {
            metal.device = MTLCreateSystemDefaultDevice()
            metal.framebufferOnly = false
            metal.pixelFormat = .bgra8Unorm
            layer.addSublayer(metal)
            imageLayer.contentsGravity = .resizeAspect
            imageLayer.magnificationFilter = .nearest
            layer.addSublayer(imageLayer)
        }
        let scale = min(window.screen.scale, 1280 / bounds.width)
        let pixels = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if metal.frame != bounds { metal.frame = bounds }
        imageLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        imageLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if metal.contentsScale != scale { metal.contentsScale = scale }
        if metal.drawableSize != pixels { metal.drawableSize = pixels }
        CATransaction.commit()
        ready?(metal)
    }
}

private struct SwitchDisplay: UIViewRepresentable {
    let surface: SwitchSurface
    let onTouches: (([CGPoint]) -> Void)?
    let start: (CAMetalLayer) -> Void
    func makeUIView(context: Context) -> UIView { Container() }
    func updateUIView(_ view: UIView, context: Context) {
        surface.ready = start
        if (surface.onTouches == nil) != (onTouches == nil) { surface.onTouches = onTouches }
        (view as? Container)?.surface = surface
        view.setNeedsLayout()
    }
    final class Container: UIView {
        var surface: SwitchSurface?
        override func didMoveToWindow() { super.didMoveToWindow(); setNeedsLayout() }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let surface, window != nil, !bounds.isEmpty else { return }
            GameDisplaySurface.mount(surface, in: self)
            surface.setNeedsLayout()
        }
    }
}

struct SwitchPlayerView: View {
    let game: Game
    @Environment(LibraryStore.self) private var library
    @Environment(SkinStore.self) private var skins
    @Environment(ProStore.self) private var pro
    @Environment(MappingStore.self) private var mappings
    @Environment(TouchLayoutStore.self) private var layouts
    @Environment(ControllerManager.self) private var pad
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @Environment(SystemControls.self) private var controls
    @State private var session = SwitchSession()
    @State private var surface = SwitchSurface()
    @State private var showMenu = false
    @AppStorage(FrameRate.showKey) private var showFrameRate = false
    @State private var exitConfirmation = ExitConfirmation()
    @State private var showControlSettings = false
    @State private var showPreferences = false
    @State private var showMusicProviders = false
    @State private var showPauseSound = false
    @State private var menuIndex = 0
    @State private var menuHold: DispatchWorkItem?
    @State private var pickingKeys = false
    @State private var keyError: String?
    @State private var keysReady = FileManager.default.fileExists(atPath: SwitchCore.keysURL.path)
    /// Touch screen mode: the on-screen controls step aside so the whole picture takes touches, as the Switch's
    /// screen does in handheld play. Remembered for all Switch games.
    @AppStorage("switch.touchScreenMode") private var touchScreenMode = false

    // The half-open iPhone Duo: the picture above the fold and the controls below it, as the other consoles do.
    @State private var hingeClosed: Bool?
    @State private var hingePartiallyOpen = false

    private func hingeSplit(_ geometry: GeometryProxy) -> (screen: CGRect, controls: CGRect)? {
        guard hingePartiallyOpen else { return nil }
        let duo = DuoSkinLayout(geometry: geometry, hingeClosed: hingeClosed, partiallyOpen: true)
        // Only upright (the fold across); held sideways the usual landscape layout stays.
        guard duo.foldAcross, let screen = duo.screen, let controls = duo.controls else { return nil }
        return (screen, controls)
    }

    /// The touch controller shows unless a game controller is connected. Test hook: `-forceTouchPad` shows it anyway
    /// (simulators report a connected controller).
    private var showsTouchPad: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-forceTouchPad") { return true }
        #endif
        return !pad.isConnected && !touchScreenMode
    }

    private var needsKeys: Bool { library.fileURL(for: game).pathExtension.lowercased() != "nro" && !keysReady }

    private var errorActions: [GameProblemView.Action] {
        if session.missingUpdate {
            return [.init(title: "Add the update", systemImage: "square.and.arrow.down", primary: true) {
                        dismiss()
                        // Close the game's sheet too, then open Add games once both have gone.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { app.selectedGame = nil }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { app.showAddGames = true }
                    },
                    .init(title: "Back to library") { dismiss() }]
        }
        var actions: [GameProblemView.Action] = [
            .init(title: "Try again", systemImage: "arrow.clockwise", primary: true) { resetSession() }]
        if library.fileURL(for: game).pathExtension.lowercased() != "nro" {
            actions.append(.init(title: "Replace Switch keys", systemImage: "key") { pickingKeys = true })
        }
        actions.append(.init(title: "Back to library") { dismiss() })
        return actions
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if needsKeys {
                GameProblemView(
                    game: game, eyebrow: "SWITCH KEYS NEEDED",
                    message: keyError ?? "Choose the prod.keys file from your Switch to open this game.",
                    symbol: "key.fill",
                    actions: [.init(title: "Import prod.keys", systemImage: "key", primary: true) { pickingKeys = true },
                              .init(title: "Back to library") { dismiss() }])
            } else if let error = session.error {
                GameProblemView(game: game, eyebrow: session.missingUpdate ? "UPDATE NEEDED" : "GAME STOPPED",
                                message: keyError ?? error,
                                symbol: session.missingUpdate ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill",
                                details: session.errorDetails, actions: errorActions, recordsReport: true)
            } else {
                GeometryReader { area in
                    let style = skins.builtIn(for: game.system, isPro: pro.isPro)
                    let overlay = skins.display(for: game.system) == .overlay
                    BuiltInPlayArea(size: area.size, system: game.system, style: style, input: session.input,
                                    showsPad: showsTouchPad, displayAspect: 16.0 / 9,
                                    overlayOpacity: overlay ? skins.opacity(for: game.system) : nil,
                                    overlayLook: skins.overlayLook(for: game.system), overlayTint: skins.overlayTint(for: game.system),
                                    layout: layouts.layout(for: game, isPro: pro.isPro, overlay: overlay),
                                    quickActions: skins.quickActions(for: game),
                                    onQuickAction: { action in
                                        if action == .controls { showControlSettings = true } else if action == .menu { showMenu = true }
                                    },
                                    hinge: overlay ? nil : hingeSplit(area),
                                    menu: { showMenu = true }) { _ in
                        SwitchDisplay(surface: surface, onTouches: session.takesTouches ? { session.touch($0) } : nil) { layer in
                            let preferences = GamePreferences.read(game.id)
                            session.start(game: library.fileURL(for: game), layer: layer, imageLayer: surface.imageLayer,
                                          renderScale: preferences.profile().switchRenderScale,
                                          language: GameLanguage.environment(for: .nintendoSwitch,
                                                                             language: preferences.language(for: .nintendoSwitch))?.value,
                                          controller: preferences.switchController)
                        }.aspectRatio(16.0 / 9, contentMode: .fit)
                        // Centred on the game's screen, not on the whole view, where it sat over the controls.
                        .overlay {
                            if !session.rendering { GameLoadingView(game: game) }
                        }
                        .overlay(alignment: .topLeading) {
                            if showFrameRate, session.rendering, session.measuredFPS > 0 {
                                FrameRateBadge(fps: session.measuredFPS).padding(8)
                            }
                        }
                    }
                }
                // The on-screen controls have their own menu button, so this one is only for play with a controller,
                // when they're hidden; on top of the touch skin it covered ZR.
                if !showsTouchPad {
                    VStack {
                        HStack {
                            Spacer()
                            Button { showMenu = true } label: {
                                Image(systemName: "pause.fill").padding(11).background(.black.opacity(0.55), in: Circle())
                            }.accessibilityLabel("Pause game")
                        }
                        Spacer()
                    }.padding(8)
                }
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .observeDuoHinge { closed, partial in
            hingeClosed = closed
            hingePartiallyOpen = partial
        }
        .onAppear {
            session.input.system = game.system
            session.input.mapping = mappings.active(for: game, isPro: pro.isPro)
        }
        .recordsFrameRate(game: game.id, running: !showMenu && phase == .active && session.rendering) { session.measuredFPS }
        .onDisappear { session.stop() }
        .keepsScreenAwakeWhilePlaying()
        .onChange(of: session.finished) { if session.finished { dismiss() } }
        .onChange(of: showMenu) { session.pause(showMenu || phase != .active) }
        .onChange(of: controls.gameLevel) { session.setVolume(controls.gameLevel) }
        .onChange(of: phase) { session.pause(showMenu || phase != .active) }
        // The same pause card as the other consoles: resume, game settings, touch controls (skins and layout),
        // brightness and music. It used to be a bare dialog with only "Return to library".
        .overlay { if showMenu { pauseMenu } }
        .overlay { ExitConfirmationCard(confirmation: exitConfirmation, gameTitle: game.title) { session.stop(); dismiss() } }
        .onChange(of: showMenu) {
            if !showMenu { exitConfirmation.dismiss() }
            // While playing, controller buttons belong to the game: no menu navigation and no interface sounds
            // (players heard a click on every button press). The pause menu takes them back.
            pad.suppressNavigation = !showMenu
        }
        .modifier(InGameControls(game: game, presented: $showControlSettings, supportsImports: false))
        // The game asks for text (a name, a message): Texel's text box stands in for the Switch keyboard.
        .modifier(SwitchTextBox(session: session))
        .sheet(isPresented: $showPreferences, onDismiss: {
            session.input.mapping = mappings.active(for: game, isPro: pro.isPro)
        }) { Group { GamePreferencesView(game: game) }.texelEnvironment() }
        .onAppear {
            pad.suppressNavigation = !showMenu
            // The controller's Menu button is the game's + (SwitchCore reads it directly). Here, as on the other
            // consoles, holding it opens Texel's pause menu and pressing it in the menu closes it. Before, every press
            // also beeped and opened the app's quick panel under the game.
            pad.onRawMenu = { pressed in
                if showMenu {
                    if pressed, !showPreferences, !showControlSettings, !showMusicProviders, !showPauseSound {
                        showMenu = false
                    }
                    return
                }
                if pressed {
                    let hold = DispatchWorkItem {
                        menuHold = nil
                        showMenu = true
                    }
                    menuHold = hold
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: hold)
                } else {
                    menuHold?.cancel()
                    menuHold = nil
                }
            }
            pad.push("switch-player") { command in
                guard showMenu, !showPreferences, !showControlSettings, !showMusicProviders, !showPauseSound else { return }
                if exitConfirmation.isShown {
                    if exitConfirmation.handle(command) { session.stop(); dismiss() }
                    return
                }
                switch command {
                case .up: menuIndex = max(0, menuIndex - 1)
                case .down: menuIndex = min(menuItems.count - 1, menuIndex + 1)
                // A controller's Exit asks first, so one stray press can't end the game.
                case .confirm where focusedMenuItem == .exit: exitConfirmation.ask()
                case .confirm: if let item = focusedMenuItem { activate(item) }
                case .back: showMenu = false
                default: break
                }
            }
        }
        .onDisappear {
            pad.pop("switch-player")
            menuHold?.cancel()
            menuHold = nil
            pad.onRawMenu = nil
            pad.suppressNavigation = false
        }
        #if DEBUG
        // Test hook: `-switchKeyboardTest` asks for text through the engine's keyboard callback after 10 s.
        .task {
            guard ProcessInfo.processInfo.arguments.contains("-switchKeyboardTest") else { return }
            try? await Task.sleep(for: .seconds(10))
            session.testKeyboardRequest()
        }
        // Test hook: `-switchMenu` opens the pause menu a few seconds after the game starts.
        .task {
            guard ProcessInfo.processInfo.arguments.contains("-switchMenu") else { return }
            try? await Task.sleep(for: .seconds(6))
            showMenu = true
        }
        #endif
        .fileImporter(isPresented: $pickingKeys, allowedContentTypes: [.item]) { result in
            do {
                try SwitchCore.importKeys(result.get())
                if session.error != nil { resetSession() }
                keysReady = true
                keyError = nil
            } catch {
                if (error as NSError).code != NSUserCancelledError {
                    keyError = "Couldn’t read Switch keys from that file. Choose your prod.keys file.".localized
                }
            }
        }
    }
    private enum MenuItem: Int, CaseIterable { case resume, preferences, exit, touchScreen, touchControls }

    /// The pause menu's rows in order, for controller navigation.
    private var menuItems: [MenuItem] {
        MenuItem.allCases.filter { $0 != .touchScreen || (session.takesTouches && !pad.isConnected) }
    }

    private var focusedMenuItem: MenuItem? {
        pad.isConnected && menuItems.indices.contains(menuIndex) ? menuItems[menuIndex] : nil
    }

    private var pauseMenu: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea().onTapGesture { showMenu = false }
            GeometryReader { geometry in
                let size = CGSize(width: max(1, geometry.size.width - 24), height: max(1, geometry.size.height - 20))
                GamePauseCard(title: game.title, game: game, availableSize: size,
                              musicProviders: $showMusicProviders, soundPresented: $showPauseSound,
                              focusedAction: focusedMenuItem?.rawValue) {
                    menuRow(.resume, "Resume", "play.fill")
                    HStack(spacing: 6) {
                        menuRow(.preferences, "Game settings", "slider.horizontal.3")
                        menuRow(.exit, "Exit game", "xmark")
                    }
                    .environment(\.pauseTiles, true)
                    if showsTouchPad { PauseLookPicker(system: game.system, supportsImports: false) }
                    if menuItems.contains(.touchScreen) {
                        menuRow(.touchScreen, touchScreenMode ? "Show the controls" : "Touch screen mode",
                                touchScreenMode ? "gamecontroller" : "hand.tap")
                    }
                    menuRow(.touchControls, "Touch controls", "gamecontroller")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { menuIndex = 0 }
    }

    private func menuRow(_ item: MenuItem, _ title: String, _ symbol: String) -> some View {
        Button { activate(item) } label: {
            PauseActionLabel(title, symbol, primary: item == .resume, focused: focusedMenuItem == item, destructive: item == .exit)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pause.action.\(item)")
        .pauseTile()
    }

    private func activate(_ item: MenuItem) {
        switch item {
        case .resume: showMenu = false
        case .preferences: showPreferences = true
        case .touchControls: showControlSettings = true
        case .touchScreen: touchScreenMode.toggle(); showMenu = false
        case .exit: session.stop(); dismiss()
        }
    }

    private func resetSession() {
        session.stop()
        session = SwitchSession()
        session.input.system = game.system
        session.input.mapping = mappings.active(for: game, isPro: pro.isPro)
        keyError = nil
    }

}

/// Texel's text box for a game's text request (the Switch software keyboard).
private struct SwitchTextBox: ViewModifier {
    let session: SwitchSession
    @State private var text = ""

    private var title: String {
        guard let request = session.keyboard else { return "" }
        return request.header.isEmpty ? "Enter text".localized : request.header
    }

    private var presented: Binding<Bool> {
        // The alert closes only through its own buttons (which answer the game) or when the game closes the keyboard,
        // so the setter has nothing to do. Cancelling here used to cancel the game's NEXT request when a game asked
        // again while the previous alert was still closing (Tomodachi Life after a name it rejects).
        Binding(get: { session.keyboard != nil }, set: { _ in })
    }

    private var message: String {
        guard let request = session.keyboard else { return "" }
        let limit = request.maxLength > 0 ? String(format: "Up to %lld characters.".localized, request.maxLength) : ""
        return [request.subtitle, limit].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: presented) {
                TextField(session.keyboard.map { $0.guide.isEmpty ? $0.initial : $0.guide } ?? "", text: $text)
                    .keyboardType(session.keyboard?.numeric == true ? .numberPad : .default)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) { session.answerKeyboard(text, accepted: false) }
                Button("OK") { session.answerKeyboard(text, accepted: true) }
            } message: {
                Text(message)
            }
            .onChange(of: session.keyboard?.id) { text = session.keyboard?.initial ?? "" }
    }
}
