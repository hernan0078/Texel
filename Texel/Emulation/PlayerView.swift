import GameController
import SwiftUI
import TipKit
import UIKit

/// The layer the session draws frames into. Nearest-neighbour scaling keeps pixels sharp.
struct GameScreenView: View {
    let session: EmulatorSession
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var secondary = false
    var external = false
    var acceptsTouch: Bool?
    var screenName: String?

    var body: some View {
        let display = ExternalGameDisplay.shared
        let onTV = display.connected && display.session === session
        let hostsHardware = !secondary && external == onTV
        GameScreenSurface(session: session, crop: crop, secondary: secondary, external: external,
                          hardwareLayer: hostsHardware ? session.hardwareLayer : nil,
                          smoothPixels: session.gamePreferences.smoothPixels,
                          screenEffect: session.screenEffect,
                          acceptsTouch: acceptsTouch ?? session.usesPointer,
                          screenName: screenName ?? (session.input.system == .vita ? "Vita touch screen" : nil))
            .overlay {
                if !session.translatedLines.isEmpty, session.hardwareLayer == nil || hostsHardware {
                    TranslatedGamePicture(lines: session.translatedLines, crop: crop)
                }
            }
    }
}

private extension EnvironmentValues {
    @Entry var vitaUsesBothPanels = false
}

private struct GameScreenSurface: UIViewRepresentable {
    @Environment(\.vitaUsesBothPanels) var vitaUsesBothPanels

    let session: EmulatorSession
    let crop: CGRect
    let secondary: Bool
    let external: Bool
    let hardwareLayer: CALayer?
    let smoothPixels: Bool
    let screenEffect: ScreenEffect
    let acceptsTouch: Bool
    let screenName: String?

    func makeUIView(context: Context) -> GameSurfaceView {
        let view = GameSurfaceView()
        view.backgroundColor = .black
        view.layer.magnificationFilter = .nearest
        view.layer.minificationFilter = .linear
        view.layer.contentsGravity = .resize
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: GameSurfaceView, context: Context) {
        if external { session.tvDisplayLayer = view.layer }
        else if secondary { session.secondaryDisplayLayer = view.layer } else { session.displayLayer = view.layer }
        view.layer.magnificationFilter = smoothPixels ? .linear : .nearest
        if view.layer.contentsRect != crop {
            view.layer.contentsRect = crop
            view.redrawEffect()
        }
        view.isAccessibilityElement = screenName != nil
        view.accessibilityLabel = screenName
        view.hardwareLayer = hardwareLayer
        view.setScreenEffect(screenEffect, parameters: session.screenEffectParameters)
        if hardwareLayer == nil, view.layer.contents == nil, let frame = session.presentedSoftwareFrame {
            GameSurfaceView.show(frame, on: view.layer)
        }

        view.tracksBothPanels = vitaUsesBothPanels && session.input.system == .vita
        view.pointerInput = acceptsTouch && (session.input.system != .vita || session.phase == .running) ? session.input : nil
    }
}

/// The full-screen player: the game picture, an on-screen pad when no controller is connected, and the in-game menu.
struct PlayerView: View {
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
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var session = EmulatorSession()
    @State private var wiiPreferences = GamePreferences()
    /// The Wii disc's six-character ID, which picks the controller a game starts with.
    @State private var wiiGameID: String?
    @AppStorage("wii.motionPlus") private var defaultMotionPlus = false
    @AppStorage("wii.phoneMotion") private var defaultPhoneMotion = false
    @AppStorage("wii.stickSwing") private var defaultStickSwing = false
    @State private var translateGame = false
    @AppStorage("translation.source") private var sourceLanguage = "ja"
    @AppStorage("translation.target") private var targetLanguage = "en"
    @State private var screenshotStatus: String?
    @State private var confirmRestart = false
    @State private var exitConfirmation = ExitConfirmation()
    @State private var showPreferences = false
    @State private var touchPlayerOne = false
    @State private var showCheats = false
    @State private var vitaTouchMode: GamePreferences.VitaTouchMode = .front
    @State private var showMenu = false
    @State private var showControlSettings = false
    /// Non-nil while the player is rearranging the on-screen pad.
    @State private var layoutDraft: TouchLayout?
    @State private var layoutSelection: PadGroup?
    @State private var layoutIsLandscape = false
    @State private var menuSelection = MenuItem.resume
    /// DS: touch screen first, from this game's settings; read again when the settings close.
    @State private var dsSwapScreens = false
    /// DS: played on its side like a book, from this game's settings.
    @State private var dsBook: DSBook?
    /// Where the turned DS skin puts the top screen and the touch screen, in the player's coordinates.
    @State private var bookScreens: [CGRect] = []
    @State private var showMusicProviders = false
    @State private var showPauseSound = false
    @State private var notice: String?
    @State private var latestSlot: SaveSlot?
    @State private var menuHold: DispatchWorkItem?
    @State private var showRewind = false
    @State private var showQuickRewind = false
    @State private var hingeClosed: Bool?
    @State private var hingePartiallyOpen = false
    /// Texel shares a landscape screen with another app (Split View on an iPad or the open iPhone Duo).
    @State private var inSplitView = false
    /// Test hook value: how many moments back quick rewind opens at.
    @State private var quickRewindStartBack = 0
    @State private var paywallFeature: ProFeature?
    /// 4× fast forward was offered this session (once is enough).
    @State private var fastForwardOffered = false
    @State private var autoSaveTimer: Timer?
    @State private var secondsSinceAutoSave = 0
    /// Seconds between automatic saves for the rewind timeline. 0 turns them off.
    @AppStorage("rewindInterval") private var rewindInterval = 30
    @AppStorage("showClockInGame") private var showClockInGame = false
    @AppStorage(FrameRate.showKey) private var showFrameRate = false
    /// Ambient mode: the game's colours glow in the bars around the picture (consoles in `supportsAmbientGlow`).
    @AppStorage("ambientGlow") private var ambientGlow = true
    /// Tips for the game menu's symbol buttons, one at a time, for the buttons this console has (TexelTips).
    @State private var menuTips: TipGroup?
    @FocusState private var keyboardFocus: Bool

    /// Keep touch available when the first player's controller is unplugged.
    private var showsTouchPad: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-forceTouchPad") { return true }
        #endif
        return touchPlayerOne || !pad.isConnected || pad.navigationUsesSecondarySeat
    }

    private enum MenuItem: Int, CaseIterable {
        // Controller focus follows this order, which matches the menu: settings, restart and exit come right after the
        // game column.
        case resume, musicSource, track, playback, brightness, sound, preferences, restart, exit, quickRewind, save, load, rewind, disc
        case translate, ambientGlow, fastForward, sourceLanguage, targetLanguage, rearTouch, wiiController, motionPlus, phoneMotion, stickSwing
        case cheats, controllerLook, skinChoice, touchControls, screenshot
    }

    private var menuItems: [MenuItem] {
        MenuItem.allCases.filter { item in
            switch item {
            case .quickRewind: game.system.supportsRewind
            case .rewind: game.system.supportsSaveStates
            case .cheats: game.system.cheatDirectory != nil
            case .controllerLook: showsTouchPad
            case .skinChoice: showsTouchPad && skins.display(for: game.system) == .skin
                && PauseLookPicker.entries(for: game.system, skins: skins, supportsImports: true).count > 1
            case .disc: session.discCount > 1
            case .translate: game.system.supportsTextTranslation
            case .sourceLanguage, .targetLanguage: game.system.supportsTextTranslation && translateGame
            case .rearTouch: game.system == .vita
            case .wiiController, .motionPlus, .phoneMotion, .stickSwing: game.system == .wii
            case .ambientGlow: game.system.supportsAmbientGlow
            default: true
            }
        }
    }

    private var allowsTriggerRewind: Bool {
        game.system.allowsTriggerRewind(using: mappings.active(for: game, isPro: pro.isPro))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if ambientGlow && game.system.supportsAmbientGlow {
                AmbientGlowView(session: session).ignoresSafeArea()
            }

            GeometryReader { geo in
                let landscape = geo.size.width > geo.size.height
                let duo = DuoSkinLayout(geometry: geo, hingeClosed: hingeClosed, partiallyOpen: hingePartiallyOpen)
                let style = skins.builtIn(for: game.system, isPro: pro.isPro)
                let overlay = skins.display(for: game.system) == .overlay
                let dual = game.system == .nds || game.system == .n3ds
                // A DS opened halfway uses its open layout below (top screen above the fold, the touch screen with the
                // buttons below it), like the real handheld; split at the hinge, its picture stayed white. The 3DS keeps
                // the split: its open layout puts both screens in the top shell, across the fold.
                // Only upright: held sideways (the fold top to bottom) the usual landscape layout stays.
                let splitAtHinge = !overlay && (hingePartiallyOpen || (showsTouchPad && style.id == "duo")) && duo.foldAcross
                    && !(game.system == .nds && hingePartiallyOpen && showsTouchPad && style.usesButtonColors)
                let splitDSScreens = ExternalGameDisplay.shared.splitsDSScreens(for: session)
                // A DS game played on its side (Brain Age): the DS turned a quarter, screens side by side. Only while the
                // screen is wider than tall: held upright, the player turns the phone instead and sees the usual DS. With
                // the TV showing the top screen, the phone keeps the touch screen as usual.
                let book = splitDSScreens || !landscape ? nil : dsBook
                let displayWide = splitAtHinge ? (duo.screen.map { $0.width > $0.height } ?? landscape) : landscape
                let arrangement = skins.screenLayout(for: game.system)
                // On a squarer screen (the open Duo, an iPad) the DS skin opens flat: top screen, hinge, touch screen.
                let opensFlat = !overlay && showsTouchPad && style.usesButtonColors && !splitDSScreens && !splitAtHinge && book == nil
                    && ConsoleSkinLayout.opensDS(game.system, in: geo.size)
                let openDS: Bool? = opensFlat ? !landscape : nil
                let usualAspect: CGFloat = dual ? arrangement.aspect(system: game.system, landscape: displayWide)
                    : session.frameSize.width / session.frameSize.height
                let aspect: CGFloat = splitDSScreens ? 4.0 / 3 : (opensFlat ? DualScreenLayout.openAspect(upright: !landscape) : usualAspect)
                let imported = showsTouchPad && !overlay ? skins.importedLayout(for: game.system, landscape: landscape, duo: duo.display) : nil
                let skinHasMenu = imported.map { skin in
                    skin.items.contains { if case .action(.menu) = $0.target { return true }; return false }
                } ?? style.usesButtonColors
                // Beside another app, the DS keeps its top screen in Texel's window and puts the touch screen with
                // its controls along the bottom of the whole screen, the way a keyboard appears.
                let dsKeyboard = game.system == .nds && !splitDSScreens && showsTouchPad && !overlay && imported == nil && style.usesButtonColors
                    && (inSplitView || Self.forcesDSKeyboard) && book == nil
                // With the console's own skin, the whole DS skin turns on its side, as the real DS does in Brain Age:
                // shell, hinge, buttons and both screens. On a squarer screen (the open Duo) it is the DS opened flat,
                // so the top screen sits on one side of the fold and the touch screen among the buttons on the other.
                let bookSkin = book != nil && showsTouchPad && !overlay && imported == nil && style.usesButtonColors
                // Otherwise (a controller, the overlay, an imported skin) only the turned screens show: on the open Duo,
                // one on each side of the fold; on any other iPhone they fill the screen.
                let bookPages: [CGRect]? = book == nil ? nil
                    : (!duo.foldAcross ? duo.screen.flatMap { left in duo.controls.map { [left, $0] } } : nil) ?? DSBook.pages(in: geo.size)
                ZStack {
                    if dsKeyboard {
                        DSSingleScreen(session: session, panel: .top)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if !showMenu && !showQuickRewind && !showRewind {
                            ScreenWideKeyboard {
                                ConsoleSkinView(system: .nds, style: style, input: session.input, presentation: .keyboard,
                                                layout: currentLayout, menu: toggleMenu) { _ in
                                    DSSingleScreen(session: session, panel: .touch)
                                }
                            }
                            .frame(width: 1, height: 1)
                            .accessibilityHidden(true)
                        }
                    } else if let book, bookSkin {
                        let turned = CGSize(width: geo.size.height, height: geo.size.width)
                        let opens = ConsoleSkinLayout.opensDS(.nds, in: turned)
                        BuiltInPlayArea(size: turned, system: .nds, style: style, input: session.input, showsPad: true,
                                        displayAspect: opens ? DualScreenLayout.openAspect(upright: true) : arrangement.aspect(system: .nds, landscape: false),
                                        layout: currentLayout, quickActions: skins.activeQuickActions, onQuickAction: performQuickAction,
                                        menu: toggleMenu) { size in
                            DSScreenSlots(size: size, layout: arrangement, open: opens ? true : nil, space: "player") { bookScreens = $0 }
                        }
                        .frame(width: turned.width, height: turned.height)
                        .rotationEffect(.degrees(book.degrees))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                        if bookScreens.count == 2 {
                            DSBookPair(session: session, book: book, size: geo.size, pages: book.sources.map { bookScreens[$0] })
                        }
                    } else if let book, let bookPages {
                        DSBookPair(session: session, book: book, size: geo.size, pages: bookPages)
                    } else if let imported {
                        DeltaSkinPlayArea(session: session, layout: imported, size: geo.size, onAction: skinAction)
                    } else if splitAtHinge, let picture = duo.screen, let controls = duo.controls {
                        gamePicture(in: picture.size, landscape: displayWide, arrangement: arrangement, fill: true)
                            .frame(width: picture.width, height: picture.height)
                            .position(x: picture.midX, y: picture.midY)
                        if showsTouchPad {
                            if style.usesButtonColors {
                                ConsoleSkinView(system: game.system, style: style, input: session.input, presentation: .controls,
                                                layout: currentLayout, editor: layoutEditor, menu: toggleMenu) { _ in EmptyView() }
                                    .frame(width: controls.width, height: controls.height)
                                    .position(x: controls.midX, y: controls.midY)
                            } else {
                                let scale = min(1, controls.width / 370, controls.height / 350)
                                SkinnedPad(input: session.input, style: style, system: game.system, compact: false,
                                           layout: currentLayout, editor: layoutEditor)
                                    .frame(width: max(350, controls.width / scale - 20), height: max(330, controls.height / scale - 20))
                                    .scaleEffect(scale)
                                    .position(x: controls.midX, y: controls.midY)
                            }
                        }
                    } else {
                        BuiltInPlayArea(size: geo.size, system: game.system, style: style, input: session.input, showsPad: showsTouchPad,
                                        displayAspect: aspect, dsTouchScreenOnly: splitDSScreens,
                                        overlayOpacity: overlay ? skins.opacity(for: game.system) : nil,
                                        overlayLook: skins.overlayLook(for: game.system), overlayTint: skins.overlayTint(for: game.system), layout: currentLayout,
                                        editor: layoutEditor, quickActions: skins.activeQuickActions, onQuickAction: performQuickAction,
                                        menu: toggleMenu) { size in
                            gamePicture(in: size, landscape: displayWide, arrangement: arrangement, fill: showsTouchPad && (overlay || style.usesButtonColors),
                                        open: openDS)
                        }
                    }
                    playerHUD(showMenuButton: !showsTouchPad || (!skinHasMenu && !overlay) || (book != nil && !bookSkin))
                }
                // The turned DS skin reports where its screens are in this space.
                .coordinateSpace(.named("player"))
                .disabled(showMenu || showQuickRewind || showRewind || paywallFeature != nil)
                .accessibilityHidden(showMenu || showQuickRewind || showRewind || paywallFeature != nil)
                .onChange(of: displayWide ? arrangement.azaharOption : "default", initial: true) { _, value in
                    if game.system == .n3ds { session.setThreeDSLayout(value) }
                }
                .onChange(of: landscape && !(splitAtHinge && duo.controls != nil), initial: true) { _, wide in layoutIsLandscape = wide }
                .background(SplitViewReader { inSplitView = $0 }.allowsHitTesting(false))
            }

            if case .failed(let message) = session.phase {
                GameProblemView(game: game, eyebrow: "COULDN’T START", message: message,
                                actions: [.init(title: "Back to library", systemImage: "chevron.backward", primary: true) { exit() }],
                                recordsReport: true)
            }

            if showMenu { menu }
            if layoutDraft != nil { layoutBar }

            if showQuickRewind {
                QuickRewindView(session: session, hingeClosed: hingeClosed, partiallyOpen: hingePartiallyOpen, startBack: quickRewindStartBack) { seconds in
                    showQuickRewind = false
                    pad.suppressNavigation = true
                    session.resume()
                    if let seconds { show(String(format: "Rewound %.0f s", seconds)) }
                }
                .transition(.opacity)
            }

            if showRewind {
                RewindTimelineView(
                    session: session, game: game, interval: $rewindInterval, isPro: pro.isPro,
                    onUpgrade: { paywallFeature = .rewind }
                ) { message in
                    showRewind = false
                    pad.suppressNavigation = true
                    session.resume()
                    if let message { show(message) }
                }
                .transition(.opacity)
            }
        }
        .environment(\.vitaUsesBothPanels, game.system == .vita && vitaTouchMode == .both)
        .modifier(InGameControls(game: game, presented: $showControlSettings))
        .sheet(item: $paywallFeature) { presented in Group { PaywallView(highlight: presented) }.texelEnvironment() }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .focusable()
        .focusEffectDisabled()
        .focused($keyboardFocus)
        .onKeyPress(phases: [.down, .up]) { press in
            // Simulator convenience: arrows, Z = B, X = A, A/S = L/R, Return = Start, Tab = Select, Escape = menu.
            guard !showCheats else { return .ignored }
            let button: RetroPad? = switch press.key {
            case .upArrow: .up
            case .downArrow: .down
            case .leftArrow: .left
            case .rightArrow: .right
            case "z": .b
            case "x": .a
            case "a": .l
            case "s": .r
            case .return: .start
            case .tab: .select
            default: nil
            }
            if press.key == .escape {
                if press.phase == .down { toggleMenu() }
                return .handled
            }
            guard let button else { return .ignored }
            if press.phase == .down { session.input.keyBits |= button.bit } else { session.input.keyBits &= ~button.bit }
            return .handled
        }
        .onChange(of: controls.gameLevel, initial: true) { _, level in
            session.audio.gain = Float(level)
            #if DEBUG
            NSLog("texel-emu game volume=%.2f", level)
            #endif
        }
        .onChange(of: pro.isPro) { _, enabled in
            session.setRewindEnabled(enabled && game.system.supportsRewind)
        }
        .observeDuoHinge { closed, partial in
            hingeClosed = closed
            hingePartiallyOpen = partial
        }
        .onChange(of: session.displayedVitaFrame) { _, presented in
            if presented, game.system == .vita { library.markPlayed(game) }
        }
        .onChange(of: pad.portRevision) { updateControllerSeats() }
        .onChange(of: pad.navigationControllerID) {
            menuHold?.cancel()
            menuHold = nil
        }
        .overlay { ExitConfirmationCard(confirmation: exitConfirmation, gameTitle: game.title, exit: exit) }
        .onChange(of: showMenu) { if !showMenu { exitConfirmation.dismiss() } }
        .confirmationDialog("Restart this game?", isPresented: $confirmRestart, titleVisibility: .visible) {
            Button("Restart", role: .destructive) { session.restart(); toggleMenu() }
        } message: { Text("Progress since your last save will be lost.") }
        .sheet(isPresented: $showPreferences, onDismiss: applyControllerPreference) { Group { GamePreferencesView(game: game) }.texelEnvironment() }
        .sheet(isPresented: $showCheats) { Group { GameCheatsView(game: game, rom: library.fileURL(for: game), session: session) }.texelEnvironment() }
        .onAppear(perform: begin)
        .overlay {
            if translateGame && sourceLanguage != targetLanguage && !showMenu {
                GameTranslation(session: session, gameID: game.id, source: sourceLanguage, target: targetLanguage)
                    .id(sourceLanguage + "-" + targetLanguage)
            }
        }
        // Leaving the app (Home, lock, the app switcher, Control Center) pauses into the menu first. iOS refuses GPU work
        // from a background app, and a core still submitting frames then stops itself (PPSSPP: "Lost the Vulkan device").
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, session.phase == .running, !showMenu, layoutDraft == nil { toggleMenu() }
        }
        .recordsFrameRate(game: game.id, running: !showMenu && scenePhase == .active && session.speed <= 1) {
            session.measuredFPS
        }
        .onDisappear(perform: end)
        .keepsScreenAwakeWhilePlaying()
    }

    /// Sizes the picture to a whole number of device pixels per game pixel when one fits, otherwise to fit.
    /// Test hook: `-forceDSKeyboard` shows the Split View arrangement on the full screen.
    private static var forcesDSKeyboard: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-forceDSKeyboard")
        #else
        return false
        #endif
    }

    @ViewBuilder
    private func gamePicture(in size: CGSize, landscape: Bool, arrangement: DualScreenLayout, fill: Bool, open: Bool? = nil) -> some View {
        if ExternalGameDisplay.shared.splitsDSScreens(for: session) {
            DSSingleScreen(session: session, panel: .touch)
                .frame(width: size.width, height: size.height)
        } else if game.system == .nds {
            DSScreenPair(session: session, size: size, layout: arrangement, landscape: landscape,
                         placements: skins.display(for: game.system) == .overlay && showsTouchPad ? currentLayout : nil, open: open,
                         swapped: dsSwapScreens)
        } else {
            screen(in: size, fillViewport: fill)
        }
    }

    private func screen(in available: CGSize, fillViewport: Bool = false) -> some View {
        let size = session.frameSize
        // Read here so the screen view updates when a hardware-rendered core brings its Metal layer.
        _ = session.hardwareLayer
        let pixelScale = min(available.width * displayScale / size.width, available.height * displayScale / size.height)
        // Whole-number scaling keeps low-resolution pixel art crisp. Larger pictures (PS2, Wii, 3DS) fill the space instead,
        // and so does the PSP: its 272-line picture is 3D, and whole-number steps left a band below it in landscape.
        let pixelArt = !fillViewport && size.height <= 272 && pixelScale >= 2 && game.system != .psp
        let scale = (pixelArt ? floor(pixelScale) : pixelScale) / displayScale
        return GameScreenView(session: session, acceptsTouch: game.system == .vita ? true : nil,
                              screenName: game.system == .vita ? "Vita touch screen" : (game.system == .n3ds ? "3DS display" : nil))
            .frame(width: size.width * scale, height: size.height * scale)
            // While the core boots, the game's screen shows the loading view (never the controls around it).
            .overlay { if session.phase == .idle { GameLoadingView(game: game) } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func playerHUD(showMenuButton: Bool) -> some View {
        VStack {
            HStack {
                if showClockInGame {
                    // Deliberately faint: readable at a glance, easy to ignore.
                    TimelineView(.periodic(from: .now, by: 20)) { context in
                        Text(context.date, format: .dateTime.hour().minute())
                            .font(Theme.mono(12, weight: .medium))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.white.opacity(0.28))
                    .accessibilityLabel("Clock")
                }
                if showFrameRate, session.measuredFPS > 0 { FrameRateBadge(fps: session.measuredFPS) }
                if session.speed > 1 {
                    Label("\(session.speed)×", systemImage: "forward.fill")
                        .font(Theme.mono(12, weight: .bold))
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(.black.opacity(0.5), in: Capsule())
                }
                Spacer()
                if pad.isConnected, game.system.supportsRewind {
                    Button(action: openQuickRewind) {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 14, weight: .bold))
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Open rewind")
                }
                if showMenuButton {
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
            if session.screenEffectSlowdown {
                ScreenEffectSlowdownBanner(turnOff: turnOffScreenEffect, keep: keepScreenEffect,
                                           timeOut: { withAnimation { session.dismissScreenEffectSlowdown() } })
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
            if let notice {
                Text(notice.localized)
                    .font(Theme.display(14, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 14).frame(height: 36)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14).padding(.top, 6)
    }

    // MARK: Menu

    private var menu: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea().onTapGesture { toggleMenu() }
            GeometryReader { geometry in
                let duo = DuoSkinLayout(geometry: geometry, hingeClosed: hingeClosed, partiallyOpen: hingePartiallyOpen)
                let panel = duo.controls ?? CGRect(origin: .zero, size: geometry.size)
                let size = CGSize(width: max(1, panel.width - 24), height: max(1, panel.height - 20))
                menuCard(in: size)
                    .onChange(of: menuItems) { _, visible in
                        if !visible.contains(menuSelection) {
                            menuSelection = visible.last { $0.rawValue < menuSelection.rawValue } ?? .resume
                        }
                    }
                    .frame(width: size.width, height: size.height)
                .position(x: panel.midX, y: panel.midY)
            }
        }
    }

    private var focusedMenuItem: MenuItem? {
        pad.isConnected ? menuSelection : nil
    }

    private func moveMenuSelection(_ step: Int) {
        let items = menuItems
        guard let current = items.firstIndex(of: menuSelection) else { return }
        menuSelection = items[min(max(0, current + step), items.count - 1)]
    }

    private func menuCard(in size: CGSize) -> some View {
        let selected = focusedMenuItem
        return GamePauseCard(title: game.title, game: game, availableSize: size,
                             musicFocus: selected == .musicSource ? .source : selected == .track ? .track : selected == .playback ? .playback : nil,
                             musicProviders: $showMusicProviders, soundPresented: $showPauseSound,
                             brightnessFocused: selected == .brightness, shoulderBrightness: true, soundFocused: selected == .sound,
                             focusedAction: selected.flatMap { $0.rawValue > MenuItem.sound.rawValue ? $0.rawValue : nil }) {
            menuRow(.resume, "Resume", "play.fill")
            // The actions players reach for most, first and side by side.
            HStack(spacing: 6) {
                menuRow(.preferences, "Game settings", "slider.horizontal.3")
                menuRow(.restart, "Restart", "arrow.counterclockwise")
                menuRow(.exit, "Exit game", "xmark")
            }
            .environment(\.pauseTiles, true)
            if game.system.supportsRewind {
                menuRow(.quickRewind, pro.isPro ? "Rewind" : "Rewind · Pro", "gobackward")
            }
            HStack(spacing: 6) {
                menuRow(.save, "Save state", "square.and.arrow.down")
                menuRow(.load, "Load state", "square.and.arrow.up")
                    .disabled(latestSlot == nil)
                    .opacity(latestSlot == nil ? 0.45 : 1)
                    .accessibilityValue(latestSlot?.date.formatted(date: .omitted, time: .shortened) ?? "No save yet")
            }
            .pauseTile(2)
            if game.system.supportsSaveStates {
                menuRow(.rewind, "Saves", "clock.arrow.circlepath")
            }
            if session.discCount > 1 {
                menuRow(.disc, String(format: "Switch disc · %lld of %lld".localized, session.discNumber, session.discCount), "opticaldisc")
            }
            // Quick switches as small symbol buttons side by side; their names are for VoiceOver.
            HStack(spacing: 6) {
                if game.system.supportsTextTranslation {
                    iconToggle(.translate, "Translate game text", "character.bubble", isOn: translationEnabled.wrappedValue)
                        .popoverTip(menuTips?.currentTip as? TranslateTip)
                }
                if game.system.supportsAmbientGlow {
                    iconToggle(.ambientGlow, "Ambient glow", "light.max", isOn: ambientGlow)
                        .popoverTip(menuTips?.currentTip as? AmbientGlowTip)
                }
                iconToggle(.fastForward, "Fast forward", "forward.fill", isOn: session.speed != 1,
                           value: session.speed == 1 ? nil : "\(session.speed)×")
            }
            // Touch players only: a popover tip can't be closed from a controller, and while it is up the menu can't
            // present anything else.
            .onAppear { if menuTips == nil, GCController.controllers().isEmpty { menuTips = Self.menuTips(for: game.system) } }
            if game.system.supportsTextTranslation {
                if translateGame {
                    languagePicker(.sourceLanguage, "Game language", selection: $sourceLanguage)
                    languagePicker(.targetLanguage, "Translate to", selection: $targetLanguage)
                    if sourceLanguage == targetLanguage { Text("Choose two different languages.").font(.caption) }
                }
            }
            if game.system == .vita {
                menuRow(.rearTouch, "Vita touch input", "hand.tap", value: vitaTouchMode.title)
                if vitaTouchMode == .both {
                    Text("On the game picture, the first finger controls the front screen and the second controls the rear pad.")
                        .font(.caption)
                }
                if let touchpad = VitaRearTouchpad(controller: pad.gameControllers(touchPlayerOne: touchPlayerOne)[0]) {
                    if touchpad.surface != nil {
                        Text("Use your controller’s touchpad for rear touch.").font(.caption)
                    } else {
                        Text("For rear touch, hold the controller’s touchpad button and slide your finger.").font(.caption)
                    }
                }
            }
            if game.system == .wii {
                menuRow(.wiiController, "Wii controller", "gamecontroller.fill", value: wiiController.title)
                Text(wiiControllerHint.localized).font(.caption)
                menuToggle(.motionPlus, "Wii MotionPlus", isOn: motionPlus)
                    .onChange(of: motionPlus.wrappedValue) { updateControllerSeats() }
                menuToggle(.phoneMotion, "iPhone motion · player 1", isOn: phoneMotion)
                    .onChange(of: phoneMotion.wrappedValue) { session.setPhoneMotion(phoneMotion.wrappedValue) }
                if phoneMotion.wrappedValue { Text("Hold your phone flat with its top edge pointing toward the TV.").font(.caption) }
                menuToggle(.stickSwing, "Stick gestures", isOn: stickSwing)
                    .onChange(of: stickSwing.wrappedValue) { session.setSwing(stickSwing.wrappedValue) }
                if stickSwing.wrappedValue {
                    Text("Move with the left stick. Hold L3 and move it to swing the Nunchuk. On the touchscreen, hold the stick’s center before dragging. The right stick swings the Wii Remote.")
                        .font(.caption)
                }
            }
            if game.system.cheatDirectory != nil { menuRow(.cheats, "Cheats", "list.bullet") }
            if showsTouchPad {
                PauseLookPicker(system: game.system,
                                focus: focusedMenuItem == .controllerLook ? .display : focusedMenuItem == .skinChoice ? .skin : nil)
                    .id(MenuItem.controllerLook.rawValue)
            }
            menuRow(.touchControls, "Touch controls", "gamecontroller")
            if showsTouchPad && skins.display(for: game.system) == .skin && !skins.selection(for: game.system).hasPrefix("import:") {
                Button { beginLayoutEdit() } label: {
                    PauseActionLabel("Move on-screen buttons", "hand.draw")
                }
                .buttonStyle(.plain)
                .pauseTile()
            }
            menuRow(.screenshot, "Save screenshot", "camera")
            if let screenshotStatus { Text(screenshotStatus.localized).font(.caption) }
        }

    }

    private func wiiSetting(_ key: WritableKeyPath<GamePreferences, Bool?>, fallback: Bool) -> Binding<Bool> {
        Binding(get: { wiiPreferences[keyPath: key] ?? fallback }, set: { enabled in
            var preferences = GamePreferences.read(game.id)
            preferences[keyPath: key] = enabled
            preferences.save(game.id)
            wiiPreferences = preferences
        })
    }

    private var motionPlus: Binding<Bool> { wiiSetting(\.wiiMotionPlus, fallback: defaultMotionPlus) }

    /// The player's choice for this game, or the one its disc ID suggests.
    private var wiiController: WiiController { wiiPreferences.wiiController ?? WiiController.suggested(forGameID: wiiGameID) }

    private var wiiControllerHint: String {
        switch wiiController {
        case .nunchuk: "For 3D games such as Super Mario Galaxy."
        case .sideways: "The Remote held like an NES pad, for 2D games such as New Super Mario Bros. Wii."
        case .classic: "Two sticks and four face buttons, for games such as Xenoblade Chronicles."
        }
    }

    private func changeWiiController(by step: Int) {
        let choices = WiiController.allCases
        let current = choices.firstIndex(of: wiiController) ?? 0
        var preferences = GamePreferences.read(game.id)
        preferences.wiiController = choices[(current + step + choices.count) % choices.count]
        preferences.save(game.id)
        wiiPreferences = preferences
        updateControllerSeats()
    }

    private var phoneMotion: Binding<Bool> { wiiSetting(\.wiiPhoneMotion, fallback: defaultPhoneMotion) }

    private var stickSwing: Binding<Bool> { wiiSetting(\.wiiStickSwing, fallback: defaultStickSwing) }

    private var translationEnabled: Binding<Bool> {
        Binding(get: { translateGame }, set: { enabled in
            translateGame = enabled
            var preferences = GamePreferences.read(game.id)
            preferences.translateText = enabled
            preferences.save(game.id)
        })
    }

    private func menuToggle(_ item: MenuItem, _ title: String, isOn: Binding<Bool>) -> some View {
        let symbol = switch item {
        case .translate: "character.bubble"
        case .motionPlus: "gyroscope"
        case .phoneMotion: "iphone.radiowaves.left.and.right"
        case .stickSwing: "hand.wave"
        case .ambientGlow: "light.max"
        default: "switch.2"
        }
        return PauseToggle(title: title, symbol: symbol, isOn: isOn, focused: focusedMenuItem == item)
            .accessibilityIdentifier("pause.action.\(item)")
            .id(item.rawValue)
            .pauseTile()
    }

    private static func menuTips(for system: GameSystem) -> TipGroup? {
        switch (system.supportsAmbientGlow, system.supportsTextTranslation) {
        case (true, true): TipGroup(.ordered) { AmbientGlowTip(); TranslateTip() }
        case (true, false): TipGroup(.ordered) { AmbientGlowTip() }
        case (false, true): TipGroup(.ordered) { TranslateTip() }
        case (false, false): nil
        }
    }

    private func iconToggle(_ item: MenuItem, _ title: String, _ symbol: String, isOn: Bool, value: String? = nil) -> some View {
        PauseIconButton(title: title, symbol: symbol, isOn: isOn, value: value, focused: focusedMenuItem == item) { activate(item) }
            .accessibilityIdentifier("pause.action.\(item)")
            .id(item.rawValue)
    }

    private static let languages = ["en", "es", "ja", "fr", "de", "it", "pt", "ko", "zh-Hans", "zh-Hant"]

    private func languagePicker(_ item: MenuItem, _ title: String, selection: Binding<String>) -> some View {
        HStack {
            Text(title.localized).accessibilityHidden(true)
            Spacer(minLength: 4)
            Picker(title.localized, selection: selection) {
                ForEach(Self.languages, id: \.self) { id in
                    Text(Locale.current.localizedString(forIdentifier: id) ?? id).tag(id)
                }
            }
            .labelsHidden()
            .accessibilityLabel(title.localized)
            if focusedMenuItem == item {
                Image(systemName: "arrow.left.and.right").font(.caption).foregroundStyle(Theme.v)
                    .accessibilityHidden(true)
            }
        }
        .modifier(PauseSettingFocus(focused: focusedMenuItem == item))
        .accessibilityIdentifier("pause.action.\(item)")
        .id(item.rawValue)
    }

    private func changeLanguage(_ item: MenuItem, by step: Int) {
        let selection = item == .sourceLanguage ? $sourceLanguage : $targetLanguage
        let choices = Self.languages
        let current = choices.firstIndex(of: selection.wrappedValue) ?? 0
        selection.wrappedValue = choices[(current + step + choices.count) % choices.count]
    }

    private func menuRow(_ item: MenuItem, _ title: String, _ symbol: String, value: String? = nil) -> some View {
        let hint = item == .quickRewind && pad.hasBothTriggers && allowsTriggerRewind ? "Hold L2 + R2" : value
        return Button { activate(item) } label: {
            PauseActionLabel(title, symbol, value: hint, primary: item == .resume,
                             focused: focusedMenuItem == item, destructive: item == .exit)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pause.action.\(item)")
        .id(item.rawValue)
        .pauseTile()
    }

    private func changeVitaTouchMode(by step: Int) {
        vitaTouchMode = vitaTouchMode.next(step)
        session.setRearTouch(vitaTouchMode == .rear)
        var preferences = GamePreferences.read(game.id)
        preferences.vitaTouchMode = vitaTouchMode
        preferences.save(game.id)
    }

    private func activate(_ item: MenuItem) {
        switch item {
        case .quickRewind:
            openQuickRewind()
        case .resume:
            toggleMenu()
        case .musicSource:
            showMusicProviders = true
        case .track: MusicTransportControls.activateTrack(music, providers: $showMusicProviders)
        case .playback:
            if MusicTransportControls.canPlay(music) { music.togglePlayback() }
            else { showMusicProviders = true }
        case .translate: translationEnabled.wrappedValue.toggle()
        case .sourceLanguage, .targetLanguage: changeLanguage(item, by: 1)
        case .rearTouch: changeVitaTouchMode(by: 1)
        case .wiiController: changeWiiController(by: 1)
        case .controllerLook:
            PauseLookPicker.setDisplay(skins.display(for: game.system) == .skin ? .overlay : .skin, system: game.system, skins: skins)
        case .skinChoice: PauseLookPicker.step(1, system: game.system, skins: skins, isPro: pro.isPro, supportsImports: true)
        case .motionPlus: motionPlus.wrappedValue.toggle()
        case .phoneMotion: phoneMotion.wrappedValue.toggle()
        case .stickSwing: stickSwing.wrappedValue.toggle()
        case .ambientGlow: ambientGlow.toggle()
        case .brightness: break
        case .sound:
            showPauseSound = true
        case .save:
            // Free keeps a few slots per game; Pro has no limit.
            if !pro.isPro && session.slots().count >= ProStore.freeSaveSlots {
                paywallFeature = .saveStates
                return
            }
            // Each manual save is its own slot, so all of them appear on the rewind timeline.
            let next = (session.slots().map(\.index).max() ?? 0) + 1
            if let slot = session.saveSlot(next) {
                latestSlot = slot
                show("Saved")
            } else {
                show("Couldn't save")
            }
            toggleMenu()
        case .load:
            guard let slot = latestSlot else { return }
            show(session.loadSlot(slot) ? "Loaded" : "Couldn't load")
            toggleMenu()
        case .rewind:
            openRewind()
        case .disc:
            show(session.switchDisc() ? String(format: "Disc %lld inserted".localized, session.discNumber) : "Couldn’t switch discs")
        case .fastForward:
            // 2× is free. 4× is part of Pro: going past 2× offers it once a session, from the paused menu.
            if pro.isPro {
                session.speed = session.speed == 1 ? 2 : (session.speed == 2 ? 4 : 1)
            } else {
                if session.speed == 2 && !fastForwardOffered {
                    fastForwardOffered = true
                    paywallFeature = .fastForward
                }
                session.speed = session.speed == 1 ? 2 : 1
            }
        case .screenshot:
            let image = session.currentImage.map { UIImage(cgImage: $0) }
            Task { screenshotStatus = await GameScreenshot.save(image) }
        case .restart: confirmRestart = true
        case .preferences: showPreferences = true
        case .cheats: showCheats = true
        case .touchControls:
            showControlSettings = true
        case .exit:
            exit()
        }
    }

    /// A shortcut in the bezel under the picture.
    private func performQuickAction(_ action: QuickAction) {
        guard layoutDraft == nil else { return }
        switch action {
        case .none: break
        case .quickRewind: openQuickRewind()
        case .rewind: openRewind()
        case .saveState:
            if !pro.isPro && session.slots().count >= ProStore.freeSaveSlots {
                paywallFeature = .saveStates
            } else if let slot = session.saveSlot((session.slots().map(\.index).max() ?? 0) + 1) {
                latestSlot = slot
                show("Saved")
            } else {
                show("Couldn't save")
            }
        case .loadState:
            if let slot = latestSlot { show(session.loadSlot(slot) ? "Loaded" : "Couldn't load") } else { show("No save yet") }
        case .fastForward:
            let offersFourTimes = !pro.isPro && session.speed == 2 && !fastForwardOffered
            session.speed = session.speed == 1 ? 2 : (session.speed == 2 && pro.isPro ? 4 : 1)
            if offersFourTimes {
                // During play a note is enough; the paywall would stop the game.
                fastForwardOffered = true
                show("Normal speed · 4× is part of Texel Pro")
            } else {
                show(session.speed == 1 ? "Normal speed" : String(format: "%lld× speed".localized, session.speed))
            }
        case .controls: showControlSettings = true
        case .menu: toggleMenu()
        }
    }

    /// Buttons an imported skin can carry besides the game's own.
    private func skinAction(_ action: DeltaSkin.Action, pressed: Bool) {
        switch action {
        case .menu:
            if pressed { toggleMenu() }
        case .rewind:
            if pressed { openQuickRewind() }
        case .quickSave:
            guard pressed else { return }
            if !pro.isPro && session.slots().count >= ProStore.freeSaveSlots {
                paywallFeature = .saveStates
            } else if let slot = session.saveSlot((session.slots().map(\.index).max() ?? 0) + 1) {
                latestSlot = slot
                show("Saved")
            }
        case .quickLoad:
            if pressed, let slot = latestSlot { show(session.loadSlot(slot) ? "Loaded" : "Couldn't load") }
        case .toggleFastForward:
            if pressed { session.speed = session.speed == 1 ? 2 : 1 }
        case .fastForward:
            session.speed = pressed ? 2 : 1
        }
    }

    // MARK: Moving the on-screen buttons

    private var currentLayout: TouchLayout {
        layoutDraft ?? touchLayouts.layout(for: game, isPro: pro.isPro, overlay: skins.display(for: game.system) == .overlay)
    }

    private var layoutEditor: PadLayoutEditor? {
        guard layoutDraft != nil else { return nil }
        return PadLayoutEditor(selection: $layoutSelection) { group, placement in
            layoutDraft?.set(placement, for: group, landscape: layoutIsLandscape)
        }
    }

    /// Closes the menu and keeps the game paused while the pad is rearranged.
    private func beginLayoutEdit() {
        layoutDraft = touchLayouts.layout(for: game, isPro: pro.isPro)
        layoutSelection = nil
        showMenu = false
        session.pause()
    }

    private func endLayoutEdit(save: Bool, thisGameOnly: Bool = false) {
        if save, let draft = layoutDraft { touchLayouts.save(draft, for: game, thisGameOnly: thisGameOnly) }
        layoutDraft = nil
        layoutSelection = nil
        // The game resumes, so the controller goes back to the game: no menu navigation or interface sounds.
        pad.suppressNavigation = true
        session.resume()
    }

    private func resize(_ step: CGFloat) {
        guard let group = layoutSelection, var placement = layoutDraft?.placement(group, landscape: layoutIsLandscape) else { return }
        placement.scale = min(1.8, max(0.6, placement.scale + step))
        layoutDraft?.set(placement, for: group, landscape: layoutIsLandscape)
    }

    /// The bar shown while rearranging: size for the selected part, reset, and where to save.
    private var layoutBar: some View {
        VStack(spacing: 10) {
            Text(layoutSelection.map { "\($0.title) selected" } ?? "Drag a part of the pad to move it")
                .font(Theme.display(14, weight: .semibold))
            HStack(spacing: 10) {
                Button { resize(-0.1) } label: { Image(systemName: "minus.magnifyingglass").frame(width: 40, height: 36) }
                    .disabled(layoutSelection == nil).accessibilityLabel("Smaller")
                Button { resize(0.1) } label: { Image(systemName: "plus.magnifyingglass").frame(width: 40, height: 36) }
                    .disabled(layoutSelection == nil).accessibilityLabel("Larger")
                Button("Reset") { layoutDraft?.reset(landscape: layoutIsLandscape) }
                Button("Cancel") { endLayoutEdit(save: false) }
            }
            .buttonStyle(.bordered)
            HStack(spacing: 10) {
                Button("Save for \(game.system.tag)") { endLayoutEdit(save: true) }
                    .buttonStyle(.borderedProminent)
                Button {
                    if pro.isPro { endLayoutEdit(save: true, thisGameOnly: true) } else { paywallFeature = .touchLayout }
                } label: {
                    HStack(spacing: 6) {
                        Text("Save for this game")
                        if !pro.isPro { ProBadge() }
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .font(.callout)
        .foregroundStyle(.white)
        .padding(14)
        .glassCard(cornerRadius: 22)
        .padding(.horizontal, 16)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, 8)
    }

    private func toggleMenu() {
        // Menu while the exit question is up answers it with "keep playing".
        if exitConfirmation.isShown { exitConfirmation.dismiss(); return }
        showMenu.toggle()
        menuSelection = .resume
        pad.suppressNavigation = !showMenu
        if showMenu { session.pause() } else { session.resume() }
    }

    private func openQuickRewind() {
        guard game.system.supportsRewind, !showQuickRewind, !showRewind, layoutDraft == nil,
              paywallFeature == nil, session.phase == .running || showMenu else { return }
        guard pro.isPro else {
            if !showMenu { toggleMenu() }
            paywallFeature = .rewind
            return
        }
        showMenu = false
        session.pause()
        pad.suppressNavigation = false
        withAnimation(.easeOut(duration: 0.18)) { showQuickRewind = true }
    }

    private func openRewind() {
        guard game.system.supportsSaveStates else { return }
        showMenu = false
        session.pause()
        pad.suppressNavigation = false
        withAnimation { showRewind = true }
    }

    /// Counts seconds of actual play and writes an automatic save each time the interval is reached.
    private func tickAutoSave() {
        // Eligible systems use a fixed interval for Free and the selected interval for Pro.
        let interval = pro.isPro ? rewindInterval : RewindTimelineView.freeInterval
        let limit = pro.isPro ? RewindTimelineView.autoLimit : RewindTimelineView.freeAutoLimit
        guard game.system.supportsAutoSave, interval > 0, session.phase == .running, !showMenu, !showRewind else { return }
        secondsSinceAutoSave += 1
        guard secondsSinceAutoSave >= interval else { return }
        secondsSinceAutoSave = 0
        let autos = session.slots(kind: .auto)
        session.saveSlot((autos.map(\.index).max() ?? 0) + 1, kind: .auto)
        // `slots` is newest first; drop whatever falls past the limit.
        autos.dropFirst(limit - 1).forEach(SaveStateStore.delete)
        // The first time Free replaces its oldest automatic save, say once that Pro keeps more.
        if !pro.isPro, autos.count >= limit, !UserDefaults.standard.bool(forKey: "pro.autoSaveNoteShown") {
            UserDefaults.standard.set(true, forKey: "pro.autoSaveNoteShown")
            show("Automatic save · Texel Pro keeps up to 40")
        }
    }

    /// From the slowdown notice: this game plays without its effect from now on.
    private func turnOffScreenEffect() {
        var preferences = GamePreferences.read(game.id)
        preferences.screenEffect = ScreenEffect.none
        preferences.save(game.id)
        withAnimation { session.setScreenEffect(.none, for: game.system) }
        show("Screen effect off")
    }

    /// From the slowdown notice: keep the effect and don't ask again for this game.
    private func keepScreenEffect() {
        var preferences = GamePreferences.read(game.id)
        preferences.keepsScreenEffectWhenSlow = true
        preferences.save(game.id)
        withAnimation { session.dismissScreenEffectSlowdown() }
    }

    private func show(_ text: String) {
        let text = text.localized
        withAnimation { notice = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation { if notice == text { notice = nil } }
        }
    }

    // MARK: Lifecycle

    private func updateControllerSeats() {
        session.updatePlayers(pad.gameControllers(touchPlayerOne: touchPlayerOne), motionPlus: game.system == .wii && motionPlus.wrappedValue,
                              wiiController: game.system == .wii ? wiiController : .nunchuk)
    }

    private func applyControllerPreference() {
        let preferences = GamePreferences.read(game.id)
        session.setScreenEffect(preferences.screenEffect(for: game.system), for: game.system,
                                keepWhenSlow: preferences.keepsScreenEffectWhenSlow == true)
        session.dsTopScreenOnTV = game.system == .nds && preferences.dsTopScreenOnTV == true
        dsSwapScreens = game.system == .nds && preferences.dsSwapScreens == true
        dsBook = game.system == .nds && FoldingPhone.isCurrent ? preferences.dsBook : nil
        #if DEBUG
        if let side = UserDefaults.standard.string(forKey: "dsBook"), game.system == .nds { dsBook = DSBook(rawValue: side) }
        #endif
        touchPlayerOne = game.system.supportsTouchMultiplayer && preferences.touchPlayerOne == true
        // Game settings can change the Wii controller while the game runs.
        if game.system == .wii { wiiPreferences = preferences }
        updateControllerSeats()
    }

    private func begin() {
        if game.system == .vita {
            vitaTouchMode = GamePreferences.read(game.id).vitaTouchMode ?? .front
            session.setRearTouch(vitaTouchMode == .rear)
        }
        if game.system == .wii {
            wiiPreferences = GamePreferences.read(game.id)
            wiiGameID = GameIdentifier.serial(primary: library.fileURL(for: game), extras: [], system: .wii)
        }
        translateGame = game.system.supportsTextTranslation && GamePreferences.read(game.id).translateText == true
        keyboardFocus = true
        latestSlot = SaveStateStore.slots(for: game.id).first
        if game.system != .vita { library.markPlayed(game) }
        session.input.mapping = mappings.active(for: game, isPro: pro.isPro)
        // Quick rewind keeps the last half minute in memory while playing; only Pro uses it.
        session.setRewindEnabled(pro.isPro && game.system.supportsRewind)
        applyControllerPreference()
        session.setPhoneMotion(phoneMotion.wrappedValue && game.system == .wii)
        session.setSwing(stickSwing.wrappedValue && game.system == .wii)
        ExternalGameDisplay.shared.session = session
        let launch = GameCubeDiscSet.launch(for: game, in: library)
        session.start(game: game, fileURL: launch.file, discNumbers: launch.discNumbers)

        pad.suppressNavigation = true
        if allowsTriggerRewind {
            pad.onRewindShortcut = {
                guard !touchPlayerOne, !showMenu, session.phase == .running, allowsTriggerRewind else { return }
                openQuickRewind()
            }
        }
        pad.push("player") { command in
            guard showMenu, !showRewind, !showQuickRewind, !showCheats else { return }
            if exitConfirmation.isShown {
                if exitConfirmation.handle(command) { exit() }
                return
            }
            switch command {
            case .up: moveMenuSelection(-1)
            case .down: moveMenuSelection(1)
            case .right:
                switch focusedMenuItem {
                case .musicSource, .track, .save, .preferences, .restart, .translate, .ambientGlow: moveMenuSelection(1)
                case .rearTouch: changeVitaTouchMode(by: 1)
                case .controllerLook: PauseLookPicker.setDisplay(.overlay, system: game.system, skins: skins)
                case .skinChoice: PauseLookPicker.step(1, system: game.system, skins: skins, isPro: pro.isPro, supportsImports: true)
                case .wiiController: changeWiiController(by: 1)
                case .sourceLanguage, .targetLanguage: changeLanguage(menuSelection, by: 1)
                case .brightness: controls.nudgeBrightness(1.0 / 16)
                case .playback: music.next()
                default: break
                }
            case .left:
                switch focusedMenuItem {
                case .load, .track, .restart, .exit: moveMenuSelection(-1)
                case .ambientGlow where game.system.supportsTextTranslation: moveMenuSelection(-1)
                case .fastForward where game.system.supportsTextTranslation || game.system.supportsAmbientGlow: moveMenuSelection(-1)
                case .rearTouch: changeVitaTouchMode(by: -1)
                case .controllerLook: PauseLookPicker.setDisplay(.skin, system: game.system, skins: skins)
                case .skinChoice: PauseLookPicker.step(-1, system: game.system, skins: skins, isPro: pro.isPro, supportsImports: true)
                case .wiiController: changeWiiController(by: -1)
                case .sourceLanguage, .targetLanguage: changeLanguage(menuSelection, by: -1)
                case .brightness: controls.nudgeBrightness(-1.0 / 16)
                case .playback: music.previous()
                default: break
                }
            case .previousTab, .nextTab:
                guard !showMusicProviders, !showPauseSound, !showControlSettings, !showPreferences,
                      !confirmRestart, paywallFeature == nil, layoutDraft == nil else { return }
                controls.adjustPauseShoulder(command)
            // A controller's Exit asks first, so one stray press can't end the game.
            case .confirm where menuSelection == .exit: exitConfirmation.ask()
            case .confirm: if menuItems.contains(menuSelection) { activate(menuSelection) }
            case .back: toggleMenu()
            default: break
            }
        }
        // The controller's Menu button does two jobs here: a tap is Start, a hold opens this menu.
        pad.onRawMenu = { pressed in
            if showRewind || showQuickRewind || showCheats { return }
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
                // On the Wii the pause button is Plus, which the core reads from R.
                if !touchPlayerOne && !pad.navigationUsesSecondarySeat {
                    session.input.pulse(game.system == .wii ? .r : .start)
                }
            }
        }

        if game.system.supportsAutoSave {
            autoSaveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in tickAutoSave() }
        }

        #if DEBUG
        runDebugScript()
        // UserDefaults reads -rewindInterval from the launch arguments for this run.
        let arguments = ProcessInfo.processInfo.arguments
        // Test hook: `-pointerTap <x>,<y>` holds a finger on the game picture (0...1 from its top left corner)
        // from 6 s to 8 s after the game starts, for cores with a touch screen.
        if let at = arguments.firstIndex(of: "-pointerTap"), at + 1 < arguments.count {
            let parts = arguments[at + 1].split(separator: ",").compactMap { Float($0) }
            if parts.count == 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    session.input.setPointer(x: parts[0], y: parts[1], pressed: true)
                    NSLog("texel-emu pointer down %.2f,%.2f usesPointer=%d", parts[0], parts[1], session.usesPointer ? 1 : 0)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                    session.input.setPointer(x: parts[0], y: parts[1], pressed: false)
                }
            }
        }
        if let at = arguments.firstIndex(of: "-openRewindAfter"), at + 1 < arguments.count, let delay = Double(arguments[at + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                openRewind()
            }
        }
        #endif
    }

    private func end() {
        if ExternalGameDisplay.shared.session === session { ExternalGameDisplay.shared.session = nil }
        menuHold?.cancel()
        menuHold = nil
        autoSaveTimer?.invalidate()
        autoSaveTimer = nil
        session.stop()
        pad.pop("player")
        pad.onRawMenu = nil
        pad.onRewindShortcut = nil
        pad.suppressNavigation = false
    }

    private func exit() {
        session.stop()
        dismiss()
    }

    #if DEBUG
    /// Test hook: `-inputScript 20:a+b,26:a:0.2;-0.3,40:a*8` presses buttons at the given seconds. An optional
    /// `leftStick:x;y` sets the left stick. Coordinates after a button set the right stick or Wii pointer. `*n` holds
    /// the buttons for n seconds instead of 0.4. For Vita, `frontPanel` and `rearPanel` select the target of subsequent touches.
    private func runInputScript(_ given: String? = nil) {
        let arguments = ProcessInfo.processInfo.arguments
        if given == nil {
            // Test hook: a script written to Documents/texel-live-input.txt while the game runs plays from that moment.
            let live = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("texel-live-input.txt")
            try? FileManager.default.removeItem(at: live)
            var lastSeen: Date?
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                guard let date = (try? FileManager.default.attributesOfItem(atPath: live.path))?[.modificationDate] as? Date,
                      date != lastSeen, let text = try? String(contentsOf: live, encoding: .utf8) else { return }
                lastSeen = date
                NSLog("texel-emu live input: %@", text)
                runInputScript(text)
            }
        }
        let script: String
        if let given { script = given } else {
            guard let at = arguments.firstIndex(of: "-inputScript"), at + 1 < arguments.count else { return }
            script = arguments[at + 1]
        }
        let names: [String: RetroPad] = [
            "a": .a, "b": .b, "x": .x, "y": .y, "l": .l, "r": .r, "l2": .l2, "r2": .r2, "start": .start, "select": .select,
            "up": .up, "down": .down, "left": .left, "right": .right,
        ]
        for step in script.split(separator: ",") {
            let parts = step.split(separator: ":").map(String.init)
            guard parts.count >= 2, let time = Double(parts[0]) else { continue }
            let press = parts[1].split(separator: "*").map(String.init)
            let hold = press.count > 1 ? Double(press[1]) ?? 0.4 : 0.4
            let bits = (press.first ?? "").split(separator: "+").compactMap { names[String($0)]?.bit }.reduce(0, |)
            // The button word without its hold time ("leftStick*6" is the left stick).
            let word = press.first ?? ""
            let stick = parts.count > 2 ? parts[2].split(separator: ";").compactMap { Float($0) } : []
            DispatchQueue.main.asyncAfter(deadline: .now() + time) {
                if game.system == .vita, parts[1] == "frontPanel" || parts[1] == "rearPanel" {
                    vitaTouchMode = parts[1] == "rearPanel" ? .rear : .front
                    session.setRearTouch(vitaTouchMode == .rear)
                    return
                }
                if stick.count == 2 {
                    // `leftStick` always moves the stick, even on consoles whose touch screen takes the other coordinates.
                    if !session.usesPointer || word == "leftStick" {
                        let index = word == "leftStick" ? 0 : 1
                        session.input.setTouchStick(index, x: stick[0], y: stick[1])
                        NSLog("texel-emu stick=%d x=%.2f y=%.2f frame=%d", index, stick[0], stick[1], session.frameCount)
                    } else {
                        // `-rawPointer` sends the numbers straight to the core, for measuring its own mapping.
                        if arguments.contains("-rawPointer") { session.input.pointerCalibration = (0, 0, 1, 1) }
                        if arguments.contains("-rawPointer") {
                            session.input.setPointer(x: stick[0], y: stick[1], pressed: true)
                        } else {
                            session.input.setPointer(x: (stick[0] + 1) / 2, y: (stick[1] + 1) / 2, pressed: true)
                        }
                    }
                }
                session.input.touchBits |= bits
                NSLog("texel-emu input t=%.0f bits=%x frame=%d", time, bits, session.frameCount)
                DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
                    session.input.touchBits &= ~bits
                    // A tap on the picture lifts the finger again, so the next tap is a new press.
                    if stick.count == 2, session.usesPointer {
                        session.input.setPointer(x: (stick[0] + 1) / 2, y: (stick[1] + 1) / 2, pressed: false)
                    }
                }
            }
        }
    }

    /// Test hook: `-playerScript` saves a state after 4 s, lets the game run on, reloads it at 8 s and
    /// switches to 4× at 10 s, logging each step so a headless run can be checked.
    private func runDebugScript() {
        runInputScript()
        // Test hook: `-quickRewindAt <seconds> [-quickRewindBack <moments>]` opens quick rewind then.
        if let at = ProcessInfo.processInfo.arguments.firstIndex(of: "-quickRewindAt"), at + 1 < ProcessInfo.processInfo.arguments.count,
           let time = Double(ProcessInfo.processInfo.arguments[at + 1]) {
            if let back = ProcessInfo.processInfo.arguments.firstIndex(of: "-quickRewindBack"), back + 1 < ProcessInfo.processInfo.arguments.count {
                quickRewindStartBack = Int(ProcessInfo.processInfo.arguments[back + 1]) ?? 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + time) { openQuickRewind() }
        }
        // Test hooks: `-saveSlotAt <seconds>` saves a manual state then; `-loadSlotAt <seconds>` loads the newest one.
        let arguments = ProcessInfo.processInfo.arguments
        // Dedicated benchmark checkpoints live in the app's temporary directory.
        let benchmarkURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("texel-benchmark-\(game.id.uuidString).state")
        for (flag, capture) in [("-captureBenchmarkAt", true), ("-loadBenchmarkAt", false)] {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count,
                  let delay = Double(arguments[i + 1]), delay.isFinite, delay >= 0 else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                do {
                    if capture {
                        guard let state = session.saveState() else {
                            NSLog("texel-benchmark capture failed")
                            return
                        }
                        try state.write(to: benchmarkURL, options: .atomic)
                        NSLog("texel-benchmark captured bytes=%d", state.count)
                    } else {
                        let state = try Data(contentsOf: benchmarkURL, options: .mappedIfSafe)
                        NSLog("texel-benchmark loaded ok=%d", session.loadState(state) ? 1 : 0)
                    }
                } catch {
                    NSLog("texel-benchmark checkpoint error %@", error.localizedDescription)
                }
            }
        }
        if let at = arguments.firstIndex(of: "-saveSlotAt"), at + 1 < arguments.count, let time = Double(arguments[at + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + time) {
                let slot = session.saveSlot((session.slots().map(\.index).max() ?? 0) + 1)
                NSLog("texel-emu hook: saved %@ frame=%d", slot?.id ?? "nil", session.frameCount)
            }
        }
        if let at = arguments.firstIndex(of: "-loadSlotAt"), at + 1 < arguments.count, let time = Double(arguments[at + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + time) {
                let newest = session.slots().max { $0.date < $1.date }
                let ok = newest.map { session.loadSlot($0) } ?? false
                NSLog("texel-emu hook: loaded %@ ok=%d", newest?.id ?? "none", ok ? 1 : 0)
            }
        }
        // Test hook: `-editLayout` opens the pad editor shortly after the game starts, with one part already moved.
        if ProcessInfo.processInfo.arguments.contains("-editLayout") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                beginLayoutEdit()
                layoutSelection = .faces
                layoutDraft?.set(.init(dx: -30, dy: -24, scale: 1.2), for: .faces, landscape: layoutIsLandscape)
            }
        }
        // Test hook: `-openPauseMenu` pauses the game a few seconds in, for checking the menu's layout.
        if ProcessInfo.processInfo.arguments.contains("-openPauseMenu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if !showMenu { toggleMenu() } }
        }
        // Test hook: `-speed 4` starts in fast-forward, so a core's reported rate shows how fast it can run.
        if let at = ProcessInfo.processInfo.arguments.firstIndex(of: "-speed"), at + 1 < ProcessInfo.processInfo.arguments.count,
           let value = Int(ProcessInfo.processInfo.arguments[at + 1]) {
            session.speed = value
        }
        // Test hook: `-openExitConfirmation` opens the menu and asks the controller exit question, for checking its look.
        if ProcessInfo.processInfo.arguments.contains("-openExitConfirmation") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if !showMenu { toggleMenu() }; exitConfirmation.ask() }
        }
        // Test hook: `-openRewind <seconds>` opens the rewind timeline that many seconds in.
        if let at = ProcessInfo.processInfo.arguments.firstIndex(of: "-openRewind"), at + 1 < ProcessInfo.processInfo.arguments.count,
           let time = Double(ProcessInfo.processInfo.arguments[at + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + time) { NSLog("texel-emu hook: open rewind supported=%d", game.system.supportsSaveStates ? 1 : 0); openRewind() }
        }
        // Test hook: `-openCheats` opens the Cheats screen a few seconds in (its automatic lookup runs on open).
        if ProcessInfo.processInfo.arguments.contains("-openCheats") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { showCheats = true }
        }
        guard ProcessInfo.processInfo.arguments.contains("-playerScript") else { return }
        func after(_ seconds: Double, _ work: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
        after(4) {
            let slot = session.saveSlot(1)
            latestSlot = slot
            let size = (slot.flatMap { SaveStateStore.read($0) })?.count ?? 0
            NSLog("texel-emu script: saved slot=%@ bytes=%d frame=%d", slot?.id ?? "nil", size, session.frameCount)
        }
        after(8) {
            let ok = latestSlot.map { session.loadSlot($0) } ?? false
            NSLog("texel-emu script: loaded ok=%d frame=%d", ok ? 1 : 0, session.frameCount)
        }
        after(10) {
            session.speed = 4
            NSLog("texel-emu script: speed=4")
        }
    }
    #endif
}

/// Keeps native touch and accessibility behavior while marking a setting for gamepad input.
private struct PauseSettingFocus: ViewModifier {
    let focused: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10).frame(minHeight: 44)
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(focused ? Theme.v : .clear, lineWidth: 2)
                    .allowsHitTesting(false)
            }
    }
}

/// Offered once when a game runs below full speed with a screen effect on. It goes away by itself after a while,
/// which counts as keeping the effect for this session (Game settings can still turn it off).
private struct ScreenEffectSlowdownBanner: View {
    let turnOff: () -> Void
    let keep: () -> Void
    let timeOut: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Text("This game is running below full speed. Turning off the screen effect may help.")
                .font(Theme.display(14, weight: .semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Turn off", action: turnOff)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("player.screenEffect.turnOff")
                Button("Keep", action: keep)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("player.screenEffect.keep")
            }
            .font(Theme.display(14, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(14)
        .frame(maxWidth: 360)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .task {
            guard (try? await Task.sleep(for: .seconds(15))) != nil else { return }
            timeOut()
        }
    }
}
