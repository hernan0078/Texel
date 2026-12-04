import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    @Environment(LauncherStore.self) private var launcher
    @Environment(ControllerManager.self) private var pad
    @Environment(SystemControls.self) private var controls
    @Environment(DeviceStatus.self) private var status
    @Environment(MusicLink.self) private var music
    @Environment(MenuAudio.self) private var audio
    @Environment(SkinStore.self) private var skins
    @State private var showWhatsNew = false
    @State private var showOnboarding = false
    /// Each layout is built the first time it's shown and then kept.
    @State private var builtHome = false
    @State private var builtGrid = false
    /// The grid stays drawn under the regular layout until that has faded in over it.
    @State private var gridUnderHome = false
    @Environment(MappingStore.self) private var mappings
    @Environment(CloudSync.self) private var cloudSync
    @Environment(ProStore.self) private var pro
    @Environment(TouchLayoutStore.self) private var touchLayouts

    /// Registered for `.texelEnvironment()` on sheets and covers (see `TexelObjects`).
    private var texelObjects: TexelObjects {
        TexelObjects(cloudSync: cloudSync, app: app, library: library, launcher: launcher, pad: pad, controls: controls,
                     status: status, audio: audio, music: music, pro: pro, skins: skins, mappings: mappings,
                     touchLayouts: touchLayouts)
    }

    private var usesGrid: Bool {
        switch app.layoutMode {
        case .grid: true
        case .touch: false
        case .auto: pad.isConnected
        }
    }

    var body: some View {
        let _ = TexelObjects.shared = texelObjects
        @Bindable var app = app

        ZStack {
            AuroraBackground()

            // Both layouts stay built once shown. Building one from scratch on every switch stalled the first frames
            // (the screen showed only the background for about 100 ms) and made the regular layout's toolbar jump
            // between the top bar and the side on the open iPhone Duo.
            // Only the regular layout fades, over the grid. A fading view is drawn offscreen at its own size, and the
            // grid reaches past its frame into the side strip and the home-indicator area: faded, those parts were cut
            // off for the second the fade took on the open Duo.
            if builtGrid || usesGrid {
                ConsoleGridView(isActive: usesGrid)
                    // Drawn while it is in front or while the regular layout is still fading in over it.
                    .opacity(usesGrid || gridUnderHome ? 1 : 0)
                    .animation(nil, value: usesGrid)
                    .allowsHitTesting(usesGrid)
                    .accessibilityHidden(!usesGrid)
                    .onAppear { builtGrid = true }
            }
            if builtHome || !usesGrid {
                HomeView()
                    .opacity(usesGrid ? 0 : 1)
                    .allowsHitTesting(!usesGrid)
                    .accessibilityHidden(usesGrid)
                    .onAppear { builtHome = true }
            }

            if app.showPanel {
                QuickPanel()
                    .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .topTrailing)))
                    .zIndex(2)
            }

            VolumeHost(controls: controls).frame(width: 0, height: 0)
        }
        // After Texel closed during a game: offer that game's report once.
        .overlay(alignment: .bottom) { if !app.showPanel { CrashReportOfferCard() } }
        .animation(.spring(response: 0.5, dampingFraction: 0.86), value: usesGrid)
        .onChange(of: usesGrid) { _, grid in
            guard !grid else { return }
            gridUnderHome = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if !usesGrid { gridUnderHome = false } }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: app.showPanel)
        .sheet(item: $app.selectedGame) { game in Group {
            GameDetailView(gameID: game.id)
        }.texelEnvironment() }
        .sheet(item: $app.artworkSelection) { selection in Group {
            if let game = library.games.first(where: { $0.id == selection.id }) {
                CoverPickerSheet(game: game, initialSlot: selection.slot)
            }
        }.texelEnvironment() }
        .sheet(isPresented: $app.showSettings) { Group { SettingsView() }.texelEnvironment() }
        .sheet(isPresented: $app.showAddApp) { Group { AddAppSheet() }.texelEnvironment() }
        .sheet(isPresented: $app.showPaywall) { Group { PaywallView() }.texelEnvironment() }
        .sheet(isPresented: $app.showSkins) { Group { NavigationStack { SkinPickerView() } }.texelEnvironment() }
        .sheet(isPresented: $app.showMapping) { Group {
            NavigationStack {
                // Test hook: `-showMapping -mapping3D <system>` opens that console's first profile in the 3D view.
                if let at = ProcessInfo.processInfo.arguments.firstIndex(of: "-mapping3D"),
                   at + 1 < ProcessInfo.processInfo.arguments.count,
                   let system = GameSystem(rawValue: ProcessInfo.processInfo.arguments[at + 1]) {
                    MappingEditorView(
                        profileID: (mappings.profiles(for: system).first ?? mappings.add(name: "My \(system.name) layout", system: system)).id,
                        startIn3D: true)
                } else {
                    MappingListView()
                }
            }
        }.texelEnvironment() }
        .fullScreenCover(isPresented: $app.showAddGames) { Group { AddGamesView() }.texelEnvironment() }
        .sheet(isPresented: $showWhatsNew) { Group { WhatsNewSheet() }.texelEnvironment() }
        .fullScreenCover(isPresented: $showOnboarding) { Group {
            OnboardingView { addGames in
                if addGames { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { app.showAddGames = true } }
            }
        }.texelEnvironment() }
        .onOpenURL { url in
            switch music.handleSpotifyCallback(url) {
            case .restored:
                app.showPanel = true
                return
            case .handled, .ignored: return
            case .unrelated: break
            }
            if DeepLink.shared.handle(url) { return }
            guard url.isFileURL else { return }
            if url.pathExtension.lowercased() == "deltaskin" {
                // A skin opened from Files or another app goes to the skin library, not the game importer.
                if let skin = try? skins.importController(from: url) {
                    for system in skin.systems {
                        skins.select("import:\(skin.id)", for: system)
                    }
                    app.showSkins = true
                }
            } else {
                app.importGames([url])
            }
        }
        .onChange(of: DeepLink.shared.pendingGameID, initial: true) { _, id in
            guard let id, let game = library.games.first(where: { $0.id == id }) else { return }
            DeepLink.shared.pendingGameID = nil
            app.selectedGame = game
        }
        .task {
            CrashReporter.shared.launch()
            // Build the hidden layout once the first screen has settled, so even the first switch is a plain cross-fade.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                builtHome = true
                builtGrid = true
            }
            // Once per version, after an update: what changed (WhatsNewSheet).
            var screenshots = false
            #if DEBUG
            screenshots = ScreenshotMode.isOn
            #endif
            // First launch of a fresh install: the welcome tour (OnboardingView). Asked before What's New, which records
            // the version silently on a fresh install.
            // Players who had Texel before higher resolution became Pro keep it (HighResolution). Decided before What's
            // New records this version, which is how an existing install is told apart from a new one.
            HighResolution.markExistingInstall(hasGames: !library.games.isEmpty)
            let onboarding = !screenshots && Onboarding.shouldShow(hasGames: !library.games.isEmpty)
            if !screenshots, WhatsNew.shouldShow(hasGames: !library.games.isEmpty), !onboarding { showWhatsNew = true }
            if onboarding { showOnboarding = true }
            controls.start()
            status.start()
            audio.resumeIfWanted()
            pad.onMenu = { [app] in app.showPanel.toggle() }
            pad.onCommand = { [audio] command in
                switch command {
                case .up, .down, .left, .right, .previousTab, .nextTab: audio.play(.move)
                case .confirm, .menu, .favorite, .secondary: audio.play(.confirm)
                case .back: audio.play(.back)
                }
            }
            #if DEBUG
            // Test hook: `-jitProbe` logs whether this process may run code it generates.
            if ProcessInfo.processInfo.arguments.contains("-jitProbe") {
                var report = [CChar](repeating: 0, count: 1024)
                texel_jit_probe(&report, report.count)
                NSLog("texel-jit %@", String(cString: report))
            }
            // Test hook: `-launchSnaps`: a picture of the window every 100 ms for the first 2.5 s, in Documents/layout-snaps.
            if ProcessInfo.processInfo.arguments.contains("-launchSnaps") {
                Task { @MainActor in
                    for tenth in 0..<25 {
                        LayoutFrameProbe.snapshot(name: String(format: "launch-%04d", tenth * 100))
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
            }
            // Test hook: `-cycleLayout <count>` switches between the grid and the regular layout every 3 seconds, the same
            // change the layout buttons make, then puts the player's own setting back.
            if let at = ProcessInfo.processInfo.arguments.firstIndex(of: "-cycleLayout") {
                let args = ProcessInfo.processInfo.arguments
                let count = at + 1 < args.count ? Int(args[at + 1]) ?? 8 : 8
                let original = UserDefaults.standard.string(forKey: "layoutMode")
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(4))
                    let probe = LayoutFrameProbe()
                    for step in 0..<count {
                        let label = "\(step) \(usesGrid ? "grid→touch" : "touch→grid")"
                        probe.begin(label)
                        app.layoutMode = usesGrid ? .touch : .grid
                        if args.contains("-layoutSnaps") {
                            // `-layoutSnaps`: a picture of the window every 100 ms for 1.5 s after the switch, in
                            // Documents/layout-snaps, to see what the screen shows while the layouts change.
                            for tenth in 0..<15 {
                                LayoutFrameProbe.snapshot(name: String(format: "%02d-%@-%04d", step,
                                                                       usesGrid ? "grid" : "touch", tenth * 100))
                                try? await Task.sleep(for: .milliseconds(100))
                            }
                        } else {
                            try? await Task.sleep(for: .seconds(1.5))
                        }
                        probe.end()
                        try? await Task.sleep(for: .seconds(1.5))
                    }
                    if let original { UserDefaults.standard.set(original, forKey: "layoutMode") }
                    else { UserDefaults.standard.removeObject(forKey: "layoutMode") }
                }
            }
            // Test hook: `-importPath <file>` imports a file at launch without going through the Files picker.
            let arguments = ProcessInfo.processInfo.arguments
            let paths = arguments.indices.filter { arguments[$0] == "-importPath" && $0 + 1 < arguments.count }
                .map { URL(fileURLWithPath: arguments[$0 + 1]) }
            app.importGames(paths)
            #endif
            #if DEBUG
            // Test hook: `-padScript right,right,down,confirm` plays controller commands after launch.
            if let at = arguments.firstIndex(of: "-padScript"), at + 1 < arguments.count {
                let names: [String: PadCommand] = [
                    "up": .up, "down": .down, "left": .left, "right": .right, "confirm": .confirm, "back": .back,
                    "menu": .menu, "favorite": .favorite, "secondary": .secondary, "prev": .previousTab, "next": .nextTab,
                ]
                let script = arguments[at + 1].split(separator: ",").compactMap { names[String($0)] }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    for command in script {
                        pad.send(command)
                        try? await Task.sleep(for: .milliseconds(450))
                    }
                }
            }
            #endif
            #if DEBUG
            // Test hook: `-systemVolume <0…1>` sets the phone's volume at launch (logs the old one), for silent test
            // runs of cores Texel's game volume doesn't reach (Switch).
            if let at = arguments.firstIndex(of: "-systemVolume"), at + 1 < arguments.count, let level = Double(arguments[at + 1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    NSLog("texel-test system volume was %.2f, now %.2f", controls.volume, level)
                    controls.setVolume(level)
                }
            }
            // Test hook: `-logThermal` logs the phone's thermal state every 30 s, for long-play heat tests.
            if arguments.contains("-logThermal") {
                Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
                    let names = ["nominal", "fair", "serious", "critical"]
                    let state = ProcessInfo.processInfo.thermalState.rawValue
                    NSLog("texel-test thermal=%@ battery=%.0f%%", names[min(state, 3)], UIDevice.current.batteryLevel * 100)
                }
                UIDevice.current.isBatteryMonitoringEnabled = true
            }
            #endif
            #if DEBUG
            // Test hook: `-importSkin <file>` imports a .deltaskin at launch and selects it for its systems.
            if let at = arguments.firstIndex(of: "-importSkin"), at + 1 < arguments.count,
               let skin = try? skins.importController(from: URL(fileURLWithPath: arguments[at + 1])) {
                skin.systems.forEach { skins.select("import:\(skin.id)", for: $0) }
            }
            #endif
            #if DEBUG
            // Test hook: `-playPath <file>` adds a file to the library without the import sheet and opens it
            // (add `-autoPlay` to start it). Used to exercise a core from the command line.
            if let at = arguments.firstIndex(of: "-playPath"), at + 1 < arguments.count {
                let path = arguments[at + 1]
                let source = path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL.documentsDirectory.appendingPathComponent(path)
                if let system = RomIdentifier.system(for: source) {
                    let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    let game = Game(title: RomIdentifier.cleanTitle(from: source), system: system, folder: UUID().uuidString,
                                    fileName: source.lastPathComponent, sizeBytes: Int64(size))
                    let destination = library.fileURL(for: game)
                    try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if let files = try? DiscFiles.companions(of: source),
                       (try? files.forEach { _ = try DiscFiles.copy($0, beside: source, into: destination.deletingLastPathComponent()) }) != nil,
                       (try? FileManager.default.copyItem(at: source, to: destination)) != nil {
                        library.add([game])
                        app.selectedGame = game
                    }
                }
            }
            // Device test hooks. `-importInbox` adds every file in Documents/Inbox straight to the library
            // (files are copied there from the Mac); `-openGame <text>` then opens the first game whose title
            // contains that text, and `-autoPlay` starts it.
            // Test hook: `-installSystemFile <kind> <path in Documents>` runs the System files installer (SystemFile raw
            // value, such as switchFirmware), for files the Files picker can't be driven to on a device.
            if let at = arguments.firstIndex(of: "-installSystemFile"), at + 2 < arguments.count,
               let kind = SystemFile(rawValue: arguments[at + 1]) {
                let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appending(path: arguments[at + 2])
                let start = Date()
                do {
                    let note = try kind.install([url])
                    NSLog("texel-test installed %@ in %.1f s: %@ %@", kind.rawValue, Date().timeIntervalSince(start), kind.installed.joined(separator: ", "), note ?? "")
                } catch {
                    NSLog("texel-test install %@ failed: %@", kind.rawValue, error.localizedDescription)
                }
            }
            if let at = arguments.firstIndex(of: "-removeSystemFile"), at + 1 < arguments.count,
               let kind = SystemFile(rawValue: arguments[at + 1]) {
                kind.remove()
                NSLog("texel-test removed %@; left: %@", kind.rawValue, kind.installed.joined(separator: ", "))
            }
            if arguments.contains("-importInbox") {
                let inbox = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Inbox")
                let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
                if !files.isEmpty {
                    let session = ImportSession()
                    await session.scan(files, library: library)
                    let added = await session.commit(into: library)
                    NSLog("texel-test imported=%d problems=%@", added, session.problems.joined(separator: " | "))
                    files.forEach { try? FileManager.default.removeItem(at: $0) }
                }
            }
            // Test hook: `-n3dsSaveCheck <title>` logs a 3DS game's save and extra data folders, then exports each and
            // imports the export back, checking the files come back the same.
            if let at = arguments.firstIndex(of: "-n3dsSaveCheck"), at + 1 < arguments.count,
               let game = library.games.first(where: { $0.system == .n3ds && $0.title.localizedCaseInsensitiveContains(arguments[at + 1]) }) {
                let file = library.fileURL(for: game)
                let id = N3DSPackage.titleID(of: file)
                func digest(_ folder: URL) -> String {
                    let fm = FileManager.default
                    let items = (fm.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
                        .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                        .map { "\($0.path.replacingOccurrences(of: folder.path, with: "")):\((try? Data(contentsOf: $0))?.hashValue ?? 0)" }
                    return items.sorted().joined(separator: ",")
                }
                NSLog("texel-test 3ds-save title=%@ id=%@ file=%@ extdataID=%@", game.title, id.map { String(format: "%016llx", $0) } ?? "nil",
                      file.lastPathComponent, N3DSPackage.extDataID(inGameFile: file).map { String(format: "%llx", $0) } ?? "nil")
                if let id {
                    let save = N3DSPackage.saveFolder(forGame: id)
                    NSLog("texel-test 3ds-save hasSave=%d folder=%@", N3DSPackage.hasSave(forGame: id) ? 1 : 0, save.path)
                    if N3DSPackage.hasSave(forGame: id) {
                        let before = digest(save)
                        do {
                            let exported = try N3DSPackage.exportSave(forGame: id, named: game.title)
                            try N3DSPackage.importSave(from: exported, forGame: id)
                            NSLog("texel-test 3ds-save roundtrip=%@ files=%d", before == digest(save) ? "same" : "DIFFERENT", before.split(separator: ",").count)
                        } catch { NSLog("texel-test 3ds-save roundtrip error %@", error.localizedDescription) }
                    }
                    if let extdata = N3DSPackage.extDataFolder(forGame: id, gameFile: file) {
                        let before = digest(extdata)
                        do {
                            let exported = try N3DSPackage.exportExtData(forGame: id, gameFile: file, named: game.title)
                            try N3DSPackage.importExtData(from: exported, forGame: id, gameFile: file)
                            NSLog("texel-test 3ds-extdata folder=%@ roundtrip=%@ files=%d", extdata.path, before == digest(extdata) ? "same" : "DIFFERENT", before.split(separator: ",").count)
                        } catch { NSLog("texel-test 3ds-extdata roundtrip error %@", error.localizedDescription) }
                    } else {
                        NSLog("texel-test 3ds-extdata none")
                    }
                }
            }
            if let at = arguments.firstIndex(of: "-openGame"), at + 1 < arguments.count {
                let wanted = arguments[at + 1]
                // An exact title wins over one that merely contains the text ("Super Mario Bros." vs "… Deluxe").
                if let game = library.games.first(where: { $0.title.caseInsensitiveCompare(wanted) == .orderedSame })
                    ?? library.games.first(where: { $0.title.localizedCaseInsensitiveContains(wanted) }) {
                    NSLog("texel-test opening %@ (%@)", game.title, game.system.rawValue)
                    app.selectedGame = game
                } else {
                    NSLog("texel-test no game matching %@; library has %d", wanted, library.games.count)
                }
            }
            #endif
            #if DEBUG
            // Test hook: `-refreshArt` fetches every kind of artwork for the whole library at launch.
            if arguments.contains("-refreshArt") { _ = await library.refreshAllArt() }
            #endif
            await launcher.refreshCurated()
        }
    }
}

#if DEBUG
/// Test aid for `-cycleLayout`: logs how long each screen frame took while the layout changes, so a stutter or a
/// stalled frame during the switch shows up as numbers in the device console.
@MainActor
final class LayoutFrameProbe: NSObject {
    private var link: CADisplayLink?
    private var label = ""
    private var last: CFTimeInterval = 0
    private var start: CFTimeInterval = 0
    private var frames: [Double] = []

    func begin(_ label: String) {
        self.label = label
        frames.removeAll()
        last = 0
        start = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        if last > 0 { frames.append((link.timestamp - last) * 1000) }
        last = link.timestamp
    }

    /// Saves what the key window shows now as a small JPEG in Documents/layout-snaps.
    static func snapshot(name: String) {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("layout-snaps", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? image.jpegData(compressionQuality: 0.6)?.write(to: dir.appendingPathComponent(name + ".jpg"))
    }

    func end() {
        link?.invalidate()
        link = nil
        // The screen idles at 60 Hz here; a frame over 1.5 of those is a visible hitch.
        let budget = 1000.0 / 60
        let slow = frames.filter { $0 > budget * 1.5 }
        let worst = frames.max() ?? 0
        let missed = frames.reduce(0) { $0 + max(0, Int(($1 / budget).rounded()) - 1) }
        let list = frames.prefix(40).map { String(format: "%.0f", $0) }.joined(separator: " ")
        NSLog("texel-layout %@: %d frames, %d slow, %d missed, worst %.0f ms, first frames: %@",
              label, frames.count, slow.count, missed, worst, list)
    }
}
#endif
