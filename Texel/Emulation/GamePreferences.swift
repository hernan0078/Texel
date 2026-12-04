import SwiftUI

/// Persisted by library UUID so another title on the same core keeps its own defaults.
struct GamePreferences: Codable, Equatable {
    enum Aspect: String, Codable, CaseIterable {
        case original = "Original", standard = "4:3", wide = "16:9"

        var ratio: CGFloat? {
            switch self {
            case .original: nil
            case .standard: 4.0 / 3
            case .wide: 16.0 / 9
            }
        }
    }

    var aspect = Aspect.original
    var smoothPixels = false
    var resolution = ""
    // Optional for preferences saved before local play supported mixed inputs.
    var touchPlayerOne: Bool?
    var dsTopScreenOnTV: Bool?
    /// DS: the touch screen first (on top, or on the left in landscape) and the top screen second.
    var dsSwapScreens: Bool?
    /// DS: played on its side like a book (Brain Age); nil is the usual upright DS.
    var dsBook: DSBook?
    var translateText: Bool?

    enum VitaTouchMode: String, Codable, CaseIterable {
        case front, rear, both

        var title: String {
            switch self {
            case .front: "Front screen"
            case .rear: "Rear pad"
            case .both: "Front and rear"
            }
        }

        func next(_ step: Int) -> Self {
            let choices = Self.allCases
            let index = choices.firstIndex(of: self) ?? 0
            return choices[(index + step + choices.count) % choices.count]
        }
    }
    var vitaTouchMode: VitaTouchMode?

    private static func key(_ id: UUID) -> String { "game.preferences." + id.uuidString }

    static func read(_ id: UUID, from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key(id)), let stored = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return stored
    }

    func save(_ id: UUID, to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key(id)) }
    }

    // An unset switch inherits the setting chosen in older versions of Texel.
    var wiiMotionPlus: Bool?
    var wiiPhoneMotion: Bool?
    var wiiStickSwing: Bool?
    /// Nil starts the game with the controller `WiiController.suggested(forGameID:)` picks for it.
    var wiiController: WiiController?
    /// Nil is Automatic: a Pro Controller, or handheld for a Switch game that refuses one.
    var switchController: SwitchController?

    // Per-game PlayStation 2 (ARMSX2) core options; nil uses the core default.
    var ps2EEFloatMode: String?
    var ps2GSQueueMode: String?
    var ps2Speedups: String?

    // Enhancements; nil is off.
    /// GameCube/Wii: Dolphin's widescreen hack. PS2: the game's widescreen patch, shown at 16:9.
    var widescreen: Bool?
    /// PS2: the game's patch that renders progressive frames instead of interlaced ones.
    var noInterlacing: Bool?
    /// Loads the HD texture packs installed for the game (`TexturePacks`).
    var hdTextures: Bool?
    /// Upscales the core's picture to the screen with MetalFX instead of plain filtering (Vulkan-rendered consoles).
    /// Nil follows the performance profile (on in Performance, off otherwise).
    var metalFX: Bool?
    /// Nil follows the default profile chosen in Settings.
    var performanceProfile: PerformanceProfile?
    /// The language the console tells the game to use. Nil follows Settings' default, else the iPhone's language.
    var gameLanguage: GameLanguage?
    /// LCD grid, CRT or scanlines over the picture (`ScreenEffect`). Nil follows Settings' default for the console.
    var screenEffect: ScreenEffect?
    /// True once the player chose to keep the effect when the game ran below full speed: no more notices for this game.
    var keepsScreenEffectWhenSlow: Bool?

    func profile(global: PerformanceProfile = .global()) -> PerformanceProfile { performanceProfile ?? global }

    func usesMetalFX(for system: GameSystem, global: PerformanceProfile = .global()) -> Bool {
        metalFX ?? profile(global: global).metalFX(for: system)
    }

    /// The language this game starts in, or nil on a console that takes no language.
    func language(for system: GameSystem, global: GameLanguage? = GameLanguage.global(),
                  preferred: [String] = Locale.preferredLanguages) -> GameLanguage? {
        GameLanguage.resolve(gameLanguage, for: system, global: global, preferred: preferred)
    }

    /// The core options a game starts with: the profile's and the language, then this game's own, so a resolution
    /// chosen for the game wins.
    func launchOptions(for system: GameSystem, kind: LibretroCore.Kind, global: PerformanceProfile = .global(),
                       language: GameLanguage? = GameLanguage.global(),
                       preferred: [String] = Locale.preferredLanguages) -> [String: String] {
        // Quality on PS2, 3DS, PSP, GameCube and Wii is part of Texel Pro (HighResolution); without it, Balanced.
        let chosen = profile(global: global)
        let profile = HighResolution.allowed() || HighResolution.isFree(chosen, system: system) ? chosen : .balanced
        return profile.coreOptions(for: kind)
            .merging(GameLanguage.coreOptions(for: system, kind: kind, language: self.language(for: system, global: language, preferred: preferred))) { _, new in new }
            .merging(coreOptions(for: system)) { _, chosen in chosen }
    }

    static func supportsMetalFX(_ system: GameSystem) -> Bool { [.gamecube, .wii, .ps2, .psp, .n3ds].contains(system) }

    static func supportsWidescreen(_ system: GameSystem) -> Bool { [.gamecube, .wii, .ps2].contains(system) }

    static let ps2EEFloatChoices = ["Native", "Exact"]
    static let ps2GSQueueChoices = ["Park", "Spin", "Ordinary"]
    static let ps2SpeedupsChoices = ["Auto", "Enabled", "Disabled"]

    static func resolutions(for system: GameSystem) -> (key: String, values: [String])? {
        switch system {
        case .dreamcast: ("reicast_internal_resolution", ["640x480", "1280x960", "1920x1440"])
        case .gamecube, .wii: ("dolphin_efb_scale", ["1", "2", "3"])
        case .n3ds: ("citra_resolution_factor", ["1", "2", "3"])
        case .n64: ("mupen64plus-43screensize", ["320x240", "640x480", "960x720"])
        case .psp: ("ppsspp_internal_resolution", ["480x272", "960x544", "1440x816"])
        case .ps2: ("armsx2_upscale", ["1x", "2x", "3x", "4x"])
        default: nil
        }
    }

    func coreOptions(for system: GameSystem) -> [String: String] {
        var result: [String: String] = [:]
        if let choices = Self.resolutions(for: system), choices.values.contains(resolution),
           HighResolution.allowed() || HighResolution.isFree(resolution, system: system) {
            result[choices.key] = resolution
        }
        if system == .ps2 {
            if let fpu = ps2EEFloatMode, Self.ps2EEFloatChoices.contains(fpu) { result["armsx2_ee_fpu"] = fpu }
            if let queue = ps2GSQueueMode, Self.ps2GSQueueChoices.contains(queue) { result["armsx2_gs_queue_mode"] = queue }
            if let speed = ps2Speedups, Self.ps2SpeedupsChoices.contains(speed) { result["armsx2_speedups"] = speed }
            if widescreen == true { result["armsx2_widescreen_patches"] = "enabled"; result["armsx2_aspect_ratio"] = "16:9" }
            if noInterlacing == true { result["armsx2_no_interlacing_patches"] = "enabled" }
        }
        if system == .gamecube || system == .wii {
            if widescreen == true { result["dolphin_widescreen_hack"] = "enabled" }
            if hdTextures == true { result["dolphin_load_custom_textures"] = "enabled" }
        }
        if system == .psp, hdTextures == true { result["ppsspp_texture_replacement"] = "enabled" }
        if system == .n3ds, hdTextures == true { result["citra_custom_textures"] = "enabled" }
        return result
    }
}

struct GamePreferencesView: View {
    private enum Row: String, Identifiable {
        case performanceProfile, aspect, smooth, resolution, wiiuScreens, dualLayout, dsSwap, dsBook, ps2EEFloat, ps2GSQueue, ps2Speedups, tv, dsTopScreenOnTV, touchPlayerOne, wiiController, switchController, profile, controls
        case gameLanguage, screenEffect
        case widescreen, noInterlacing, hdTextures, texturePack, metalFX
        var id: Self { self }
        var title: String {
            switch self {
            case .performanceProfile: "Performance profile"
            case .aspect: "Aspect ratio"
            case .smooth: "Smooth pixels"
            case .resolution: "Internal resolution"
            case .wiiuScreens: "Screens"
            case .dualLayout: "Screen layout"
            case .dsSwap: "Swap screens"
            case .dsBook: "Hold sideways"
            case .wiiController: "Wii controller"
            case .switchController: "Switch controller"
            case .ps2EEFloat: "EE floating point"
            case .ps2GSQueue: "GS packet queue"
            case .ps2Speedups: "Interpreter speed-ups"
            case .tv: "Play on a TV"
            case .dsTopScreenOnTV: "Top screen on TV"
            case .touchPlayerOne: "Touch controls for Player 1"
            case .profile: "Profile"
            case .controls: "Touch controls"
            case .widescreen: "Widescreen"
            case .noInterlacing: "Sharper picture (no interlacing)"
            case .hdTextures: "HD textures"
            case .texturePack: "Add HD texture pack"
            case .metalFX: "Sharper upscaling (MetalFX)"
            case .gameLanguage: "Game language"
            case .screenEffect: "Screen effect"
            }
        }
    }

    private struct Choice: Identifiable {
        let id: String
        let title: String
        var detail: String?
    }

    let game: Game
    @Environment(MappingStore.self) private var mappings
    @Environment(ProStore.self) private var pro
    @Environment(ControllerManager.self) private var pad
    @Environment(SkinStore.self) private var skins
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var preferences: GamePreferences
    @State private var focus: Row = .aspect
    @State private var picker: Row?
    @State private var optionFocus = ""
    @State private var tvExpanded = false
    @State private var showMappingPaywall = false
    @State private var showResolutionPaywall = false
    @State private var showTouchControls = false
    /// Which Wii U pictures the player shows; the same switches as the pause menu's Display row.
    @AppStorage("wiiu.showGamePadScreen") private var showGamePadScreen = true
    @AppStorage("wiiu.padOnly") private var padOnly = false
    @State private var importingPack = false
    @State private var installingPack = false
    @State private var packMessage: String?
    @State private var installedPacks: [String] = []

    init(game: Game) {
        self.game = game
        _preferences = State(initialValue: .read(game.id))
        // A controller starts on the first row: the performance profile where the console has one.
        if PerformanceProfile.supports(game.system) && !game.usesWebPS2Core { _focus = State(initialValue: .performanceProfile) }
    }

    private var displayRows: [Row] {
        let system = game.system
        guard system != .wiiu else { return [.wiiuScreens] }
        var rows: [Row] = []
        if PerformanceProfile.supports(system) && !game.usesWebPS2Core { rows.append(.performanceProfile) }
        if ![GameSystem.nds, .n3ds].contains(system) { rows.append(.aspect) }
        if ![GameSystem.wii, .gamecube, .ps2, .psp, .n3ds].contains(system) { rows.append(.smooth) }
        if ScreenEffect.supports(system) { rows.append(.screenEffect) }
        if GamePreferences.resolutions(for: system) != nil { rows.append(.resolution) }
        if system == .nds || system == .n3ds { rows.append(.dualLayout) }
        if system == .nds { rows.append(.dsSwap) }
        // Holding the DS like a book (Brain Age) is for the iPhone Duo, open with the fold down the middle.
        if system == .nds && FoldingPhone.isCurrent { rows.append(.dsBook) }
        return rows
    }

    private var ps2Rows: [Row] {
        game.system == .ps2 && !game.usesWebPS2Core ? [.ps2EEFloat, .ps2GSQueue, .ps2Speedups] : []
    }

    private var controllerRows: [Row] {
        var rows: [Row] = [.tv]
        if game.system == .nds { rows.append(.dsTopScreenOnTV) }
        if game.system.supportsTouchMultiplayer { rows.append(.touchPlayerOne) }
        if game.system == .wii { rows.append(.wiiController) }
        if game.system == .nintendoSwitch { rows.append(.switchController) }
        return rows + [.profile, .controls]
    }

    private var enhancementRows: [Row] {
        guard !game.usesWebPS2Core else { return [] }
        var rows: [Row] = []
        if GamePreferences.supportsWidescreen(game.system) { rows.append(.widescreen) }
        if game.system == .ps2 { rows.append(.noInterlacing) }
        if GamePreferences.supportsMetalFX(game.system) { rows.append(.metalFX) }
        if TexturePacks.supports(game.system) { rows += [.hdTextures, .texturePack] }
        return rows
    }

    /// The console's language, on consoles whose core can tell the game which one to use.
    private var languageRows: [Row] {
        GameLanguage.supports(game.system) && !game.usesWebPS2Core ? [.gameLanguage] : []
    }

    private var allRows: [Row] { displayRows + languageRows + enhancementRows + ps2Rows + controllerRows }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                AdaptiveForm {
                    if !displayRows.isEmpty {
                        Section {
                            ForEach(displayRows) { row($0) }
                        } header: {
                            Text(game.title)
                        } footer: {
                            Text(game.system == .wiiu ? "Shows the TV picture and the GamePad's screen together, or one of them. Applies to every Wii U game."
                                 : game.system == .nds ? "Screen layout is for every DS game, in landscape; Swap screens is for this game and changes at once. Other display changes apply the next time you start this game."
                                 : game.system == .n3ds ? "Screen layout is for every 3DS game, in landscape. Other display changes apply the next time you start this game."
                                 : ScreenEffect.supports(game.system) ? "The screen effect changes when you go back to the game. Other display changes apply the next time you start this game."
                                 : "Display changes apply the next time you start this game.")
                        }
                    }
                    if !languageRows.isEmpty {
                        Section {
                            ForEach(languageRows) { row($0) }
                        } footer: {
                            Text("The game uses this language if it includes it; otherwise the game picks its own. Changes apply the next time you start this game.")
                        }
                    }
                    if !enhancementRows.isEmpty {
                        Section {
                            ForEach(enhancementRows) { row($0) }
                        } header: {
                            Text("Enhancements")
                        } footer: {
                            Text(enhancementFooter.localized)
                        }
                    }
                    if !ps2Rows.isEmpty {
                        Section {
                            ForEach(ps2Rows) { row($0) }
                        } header: {
                            Text("PlayStation 2 core")
                        } footer: {
                            Text("Applied before the console starts and isolated to this game.")
                        }
                    }
                } trailing: {
                    Section("Controller") {
                        ForEach(controllerRows) { row($0) }
                    }
                }
                .onChange(of: focus) { _, row in
                    if pad.isConnected { withAnimation { scroll.scrollTo(row.id, anchor: .center) } }
                }
            }
            .navigationTitle("Game settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(item: $picker) { row in choiceList(row) }
            .modifier(InGameControls(game: game, presented: $showTouchControls, supportsImports: game.system != .wiiu && !game.usesWebPS2Core))
            .sheet(isPresented: $showMappingPaywall) { Group { PaywallView(highlight: .mapping) }.texelEnvironment() }
            .sheet(isPresented: $showResolutionPaywall) { Group { PaywallView(highlight: .resolution) }.texelEnvironment() }
        }
        .onAppear {
            if !allRows.contains(focus) { focus = allRows[0] }
            pad.push("game-preferences", handle)
        }
        .onDisappear { pad.pop("game-preferences") }
        .task { refreshPacks() }
        .fileImporter(isPresented: $importingPack, allowedContentTypes: [.folder, .zip, .data]) { result in
            guard let url = try? result.get() else { return }
            installPack(url)
        }
        .onChange(of: preferences) { _, value in value.save(game.id) }
    }

    @ViewBuilder private func row(_ item: Row) -> some View {
        Group {
            switch item {
            case .performanceProfile:
                // The profile in effect; the list says whether it is the default or this game's own.
                let current = effectiveProfile.title.localized
                Button {
                    open(item)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title.localized)
                            Text(effectiveProfile.summary.localized).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(current).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title.localized)
                .accessibilityValue(current)
                .accessibilityHint(effectiveProfile.summary.localized)
            case .aspect, .resolution, .wiiuScreens, .dualLayout, .dsBook, .wiiController, .switchController, .ps2EEFloat, .ps2GSQueue, .ps2Speedups, .profile, .gameLanguage, .screenEffect:
                let current = (choices(item).first { $0.id == selected(item) }?.title ?? "").localized
                Button {
                    open(item)
                } label: {
                    HStack {
                        Text(item.title.localized)
                        Spacer()
                        Text(current.localized).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title.localized)
                .accessibilityValue(current)
            case .smooth:
                Toggle(item.title.localized, isOn: $preferences.smoothPixels)
            case .dsSwap:
                Toggle(isOn: Binding(get: { preferences.dsSwapScreens == true }, set: { preferences.dsSwapScreens = $0 })) {
                    Text(item.title.localized)
                    Text("Touch screen on top, or on the left in landscape.")
                }
            case .tv:
                DisclosureGroup(isExpanded: $tvExpanded) {
                    if ExternalGameDisplay.shared.connected {
                        Label("External display connected", systemImage: "tv")
                    }
                    Text("Connect an external display by cable, or open Screen Mirroring in Control Center and choose an AirPlay receiver on the same Wi-Fi network.")
                    Text("During play, the game appears on the TV. Use the touch controls on this device or pair a controller in Bluetooth settings.")
                } label: {
                    Label(item.title.localized, systemImage: "airplayvideo")
                }
            case .dsTopScreenOnTV:
                Toggle(isOn: Binding(get: { preferences.dsTopScreenOnTV == true }, set: { preferences.dsTopScreenOnTV = $0 })) {
                    Text(item.title.localized)
                    Text("Keep the DS touch screen on this device when a TV is connected.")
                }
            case .touchPlayerOne:
                Toggle(isOn: Binding(get: { preferences.touchPlayerOne == true }, set: { preferences.touchPlayerOne = $0 })) {
                    Text(item.title.localized)
                    Text("Connected controllers start at Player 2.")
                }
            case .controls:
                Button(item.title.localized) { showTouchControls = true }
            case .widescreen:
                Toggle(isOn: Binding(get: { preferences.widescreen == true }, set: { preferences.widescreen = $0 ? true : nil })) {
                    Text(item.title.localized)
                    Text((game.system == .ps2 ? "Uses the game's widescreen patch, where there is one." : "Draws more of the scene at the sides. Some games show glitches at the edges.").localized)
                }
            case .metalFX:
                Toggle(isOn: Binding(get: { usesMetalFX }, set: { preferences.metalFX = $0 })) {
                    Text(item.title.localized)
                    Text("Enlarges the game's picture to your screen with Apple's MetalFX, for cleaner edges than plain smoothing. Uses a little GPU time.")
                }
            case .noInterlacing:
                Toggle(isOn: Binding(get: { preferences.noInterlacing == true }, set: { preferences.noInterlacing = $0 ? true : nil })) {
                    Text(item.title.localized)
                    Text("Uses the game's patch to draw full frames instead of alternating lines, where there is one.")
                }
            case .hdTextures:
                Toggle(isOn: Binding(get: { preferences.hdTextures == true }, set: { preferences.hdTextures = $0 ? true : nil })) {
                    Text(item.title.localized)
                    Text(installedPacks.isEmpty ? "No pack added for this game yet.".localized : String(format: "Pack installed: %@".localized, installedPacks.joined(separator: ", ")))
                }
            case .texturePack:
                Button { importingPack = true } label: {
                    HStack {
                        Label(item.title.localized, systemImage: "photo.stack")
                        Spacer()
                        if installingPack { ProgressView() }
                    }
                }
                .disabled(installingPack)
                if let packMessage { Text(packMessage.localized).font(.caption).foregroundStyle(.secondary) }
                if !installedPacks.isEmpty {
                    Button("Remove texture pack", role: .destructive) {
                        TexturePacks.remove(for: game, file: library.fileURL(for: game))
                        preferences.hdTextures = nil
                        packMessage = nil
                        refreshPacks()
                    }
                }
            }
        }
        .id(item.id)
        .listRowBackground(pad.isConnected && focus == item ? Theme.brand.opacity(0.16) : nil)
        .accessibilityIdentifier("preferences." + item.rawValue)
    }

    /// The profile this game runs with: its own choice, or the default from Settings.
    private var effectiveProfile: PerformanceProfile { preferences.profile() }

    private var usesMetalFX: Bool { preferences.usesMetalFX(for: game.system) }

    private var enhancementFooter: String {
        switch game.system {
        case .gamecube, .wii: "Texture packs come as a folder or .zip named with the game's ID, such as GALE01. Changes apply the next time you start this game."
        case .ps2: "Texture packs come as a folder or .zip named with the game's serial, such as SLUS-20946. Widescreen and sharper-picture patches exist for many games, not all. Changes apply the next time you start this game."
        case .psp: "Texture packs come as a folder or .zip named with the game's ID, such as ULUS10041. Changes apply the next time you start this game."
        default: "Texture packs come as a folder or .zip named with the game's title ID. Changes apply the next time you start this game."
        }
    }

    private func refreshPacks() {
        let file = library.fileURL(for: game)
        let system = game
        Task.detached(priority: .utility) {
            let names = TexturePacks.installed(for: system, file: file)
            await MainActor.run { installedPacks = names }
        }
    }

    private func installPack(_ url: URL) {
        installingPack = true
        packMessage = "Copying the texture pack…"
        let file = library.fileURL(for: game)
        let target = game
        Task.detached(priority: .userInitiated) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let result = Result { try TexturePacks.install(url, for: target, file: file) }
            await MainActor.run {
                installingPack = false
                switch result {
                case .success(let id):
                    preferences.hdTextures = true
                    packMessage = String(format: "Added the pack for %@. HD textures are on for this game.".localized, id)
                case .failure(let error):
                    packMessage = error.localizedDescription
                }
                refreshPacks()
            }
        }
    }

    /// " · Pro" after a choice this player can't use yet.
    private func proLabel(_ title: String, free: Bool) -> String {
        free || HighResolution.allowed(isPro: pro.isPro) ? title : title + " · Pro"
    }

    private func choices(_ row: Row) -> [Choice] {
        switch row {
        case .aspect:
            return GamePreferences.Aspect.allCases.map { Choice(id: $0.rawValue, title: $0.rawValue) }
        case .performanceProfile:
            let global = PerformanceProfile.global()
            return [Choice(id: "", title: String(format: "Use default (%@)".localized, global.title.localized))]
                + PerformanceProfile.allCases.map {
                    Choice(id: $0.rawValue, title: proLabel($0.title.localized, free: HighResolution.isFree($0, system: game.system)),
                           detail: $0.summary)
                }
        case .resolution:
            let values = GamePreferences.resolutions(for: game.system)?.values ?? []
            return [Choice(id: "", title: PerformanceProfile.supports(game.system) ? "Set by profile" : "Core default")] + values.map {
                Choice(id: $0, title: proLabel($0.count == 1 ? $0 + "×" : $0, free: HighResolution.isFree($0, system: game.system)))
            }
        case .ps2EEFloat:
            return [Choice(id: "", title: "Core default (Native)")] + GamePreferences.ps2EEFloatChoices.map { Choice(id: $0, title: $0) }
        case .ps2GSQueue:
            return [Choice(id: "", title: "Core default (Park)")] + GamePreferences.ps2GSQueueChoices.map { Choice(id: $0, title: $0) }
        case .ps2Speedups:
            return [Choice(id: "", title: "Core default (Auto)")] + GamePreferences.ps2SpeedupsChoices.map { Choice(id: $0, title: $0) }
        case .dualLayout:
            return DualScreenLayout.choices(for: game.system).map { Choice(id: $0.rawValue, title: $0.name) }
        case .dsBook:
            return [Choice(id: "", title: "Off", detail: "The DS held upright, as most games are played.")]
                + DSBook.allCases.map { Choice(id: $0.rawValue, title: $0.title,
                                               detail: "For games played with the DS on its side, like Brain Age.") }
        case .wiiuScreens:
            return [Choice(id: "both", title: "Both screens"), Choice(id: "tv", title: "TV only"), Choice(id: "gamepad", title: "GamePad only")]
        case .wiiController:
            return [Choice(id: "", title: "Automatic")] + WiiController.allCases.map { Choice(id: $0.rawValue, title: $0.title) }
        case .switchController:
            return [Choice(id: "", title: "Automatic", detail: SwitchController.automaticDetail)]
                + SwitchController.allCases.map { Choice(id: $0.rawValue, title: $0.title, detail: $0.detail) }
        case .gameLanguage:
            var languages = GameLanguage.console(game.system)?.languages ?? []
            // A Switch game lists only the languages it includes, once the engine has read them from the game.
            if game.system == .nintendoSwitch, let id = SwitchPackage.titleID(of: library.fileURL(for: game)),
               let own = GameLanguage.switchGameLanguages(titleID: id & ~0x1FFF) {
                languages = own
            }
            // No choice of its own: Settings' default if there is one, else the iPhone's language. Either way the list
            // names the language the game will actually get on this console.
            let global = GameLanguage.global()
            let resolved = GameLanguage.resolve(nil, for: game.system, global: global)?.title(among: languages) ?? ""
            let first = String(format: (global == nil ? "Automatic (%@)" : "Use default (%@)").localized, resolved)
            return [Choice(id: "", title: first)] + languages.map { Choice(id: $0.rawValue, title: $0.title(among: languages)) }
        case .screenEffect:
            let global = ScreenEffect.global(for: game.system)
            return [Choice(id: "", title: String(format: "Use default (%@)".localized, global.title.localized))]
                + ScreenEffect.allCases.map { Choice(id: $0.rawValue, title: $0.title, detail: $0.summary) }
        case .profile:
            return [Choice(id: "", title: "Console default")] + mappings.profiles(for: game.system).map {
                Choice(id: $0.id.uuidString, title: $0.name)
            }
        default:
            return []
        }
    }

    private func selected(_ row: Row) -> String {
        switch row {
        case .performanceProfile: preferences.performanceProfile?.rawValue ?? ""
        case .aspect: preferences.aspect.rawValue
        case .resolution: preferences.resolution
        case .ps2EEFloat: preferences.ps2EEFloatMode ?? ""
        case .ps2GSQueue: preferences.ps2GSQueueMode ?? ""
        case .ps2Speedups: preferences.ps2Speedups ?? ""
        case .profile: mappings.choice(for: game)?.id.uuidString ?? ""
        case .wiiuScreens: showGamePadScreen ? "both" : (padOnly ? "gamepad" : "tv")
        case .dualLayout: skins.screenLayout(for: game.system).rawValue
        case .dsBook: preferences.dsBook?.rawValue ?? ""
        case .wiiController: preferences.wiiController?.rawValue ?? ""
        case .switchController: preferences.switchController?.rawValue ?? ""
        case .gameLanguage: preferences.gameLanguage?.rawValue ?? ""
        case .screenEffect: preferences.screenEffect?.rawValue ?? ""
        default: ""
        }
    }

    private func open(_ row: Row) {
        focus = row
        let options = choices(row)
        optionFocus = options.first(where: { $0.id == selected(row) })?.id ?? options.first?.id ?? ""
        picker = row
    }

    private func choose(_ id: String, for row: Row) {
        switch row {
        case .performanceProfile:
            if let profile = PerformanceProfile(rawValue: id), !HighResolution.isFree(profile, system: game.system),
               !HighResolution.allowed(isPro: pro.isPro) {
                showResolutionPaywall = true
                return
            }
            preferences.performanceProfile = PerformanceProfile(rawValue: id)
        case .aspect:
            if let aspect = GamePreferences.Aspect(rawValue: id) { preferences.aspect = aspect }
        case .resolution:
            if !id.isEmpty, !HighResolution.isFree(id, system: game.system), !HighResolution.allowed(isPro: pro.isPro) {
                showResolutionPaywall = true
                return
            }
            preferences.resolution = id
        case .ps2EEFloat:
            preferences.ps2EEFloatMode = id.isEmpty ? nil : id
        case .ps2GSQueue:
            preferences.ps2GSQueueMode = id.isEmpty ? nil : id
        case .ps2Speedups:
            preferences.ps2Speedups = id.isEmpty ? nil : id
        case .dualLayout:
            if let layout = DualScreenLayout(rawValue: id) { skins.setScreenLayout(layout, for: game.system) }
        case .dsBook:
            preferences.dsBook = DSBook(rawValue: id)
        case .wiiuScreens:
            showGamePadScreen = id == "both"
            padOnly = id == "gamepad"
        case .wiiController:
            preferences.wiiController = WiiController(rawValue: id)
        case .switchController:
            preferences.switchController = SwitchController(rawValue: id)
        case .gameLanguage:
            preferences.gameLanguage = GameLanguage(rawValue: id)
        case .screenEffect:
            preferences.screenEffect = ScreenEffect(rawValue: id)
            // A new choice gets a new chance to warn about speed.
            preferences.keepsScreenEffectWhenSlow = nil
        case .profile:
            if selected(row) != id {
                if pro.isPro { mappings.setChoice(mappings.profile(UUID(uuidString: id)), for: game) }
                else { showMappingPaywall = true }
            }
        default: break
        }
    }

    private func choiceList(_ row: Row) -> some View {
        ScrollViewReader { scroll in
            List(choices(row)) { option in
                Button {
                    choose(option.id, for: row)
                    picker = nil
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.title.localized)
                            if let detail = option.detail { Text(detail.localized).font(.footnote).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if option.id == selected(row) { Image(systemName: "checkmark").accessibilityHidden(true) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(option.id)
                .listRowBackground(pad.isConnected && option.id == optionFocus ? Theme.brand.opacity(0.16) : nil)
                .accessibilityAddTraits(option.id == selected(row) ? .isSelected : [])
            }
            .onChange(of: optionFocus, initial: true) { _, id in
                if pad.isConnected { scroll.scrollTo(id, anchor: .center) }
            }
        }
        .navigationTitle(row.title.localized)
        .accessibilityIdentifier("preferences.choices")
    }

    private func handle(_ command: PadCommand) {
        if showMappingPaywall || showTouchControls || showResolutionPaywall {
            if command == .back {
                if showResolutionPaywall { showResolutionPaywall = false }
                else if showMappingPaywall { showMappingPaywall = false }
                else { showTouchControls = false }
            }
            return
        }
        if let picker {
            let ids = choices(picker).map(\.id)
            guard let index = ids.firstIndex(of: optionFocus) else { self.picker = nil; return }
            switch command {
            case .up, .left: optionFocus = ids[max(0, index - 1)]
            case .down, .right: optionFocus = ids[min(index + 1, ids.count - 1)]
            case .confirm: choose(optionFocus, for: picker); self.picker = nil
            case .back: self.picker = nil
            default: break
            }
            return
        }
        let rows = allRows
        guard let index = rows.firstIndex(of: focus) else { return }
        switch command {
        case .up: focus = rows[max(0, index - 1)]
        case .down: focus = rows[min(index + 1, rows.count - 1)]
        case .back: dismiss()
        case .confirm:
            switch focus {
            case .performanceProfile, .aspect, .resolution, .wiiuScreens, .dualLayout, .dsBook, .wiiController, .switchController, .ps2EEFloat, .ps2GSQueue, .ps2Speedups, .profile, .gameLanguage, .screenEffect: open(focus)
            case .smooth: preferences.smoothPixels.toggle()
            case .dsSwap: preferences.dsSwapScreens = preferences.dsSwapScreens != true
            case .tv: tvExpanded.toggle()
            case .dsTopScreenOnTV: preferences.dsTopScreenOnTV = preferences.dsTopScreenOnTV != true
            case .touchPlayerOne: preferences.touchPlayerOne = preferences.touchPlayerOne != true
            case .controls: showTouchControls = true
            case .widescreen: preferences.widescreen = preferences.widescreen == true ? nil : true
            case .noInterlacing: preferences.noInterlacing = preferences.noInterlacing == true ? nil : true
            case .hdTextures: preferences.hdTextures = preferences.hdTextures == true ? nil : true
            case .metalFX: preferences.metalFX = !usesMetalFX
            case .texturePack: importingPack = true
            }
        case .left, .right:
            let forward = command == .right
            switch focus {
            case .performanceProfile, .aspect, .resolution, .wiiuScreens, .dualLayout, .dsBook, .wiiController, .switchController, .ps2EEFloat, .ps2GSQueue, .ps2Speedups, .profile, .gameLanguage, .screenEffect:
                let ids = choices(focus).map(\.id)
                if let index = ids.firstIndex(of: selected(focus)) {
                    choose(ids[min(max(index + (forward ? 1 : -1), 0), ids.count - 1)], for: focus)
                }
            case .smooth: preferences.smoothPixels = forward
            case .dsSwap: preferences.dsSwapScreens = forward
            case .tv: tvExpanded = forward
            case .dsTopScreenOnTV: preferences.dsTopScreenOnTV = forward
            case .touchPlayerOne: preferences.touchPlayerOne = forward
            case .controls, .texturePack: break
            case .widescreen: preferences.widescreen = forward ? true : nil
            case .noInterlacing: preferences.noInterlacing = forward ? true : nil
            case .hdTextures: preferences.hdTextures = forward ? true : nil
            case .metalFX: preferences.metalFX = forward
            }
        default: break
        }
    }
}
