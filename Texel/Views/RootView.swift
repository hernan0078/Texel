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
    @Environment(MappingStore.self) private var mappings

    private var usesGrid: Bool {
        switch app.layoutMode {
        case .grid: true
        case .touch: false
        case .auto: pad.isConnected
        }
    }

    var body: some View {
        @Bindable var app = app

        ZStack {
            AuroraBackground()

            if usesGrid {
                ConsoleGridView()
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            } else {
                HomeView()
                    .transition(.opacity.combined(with: .scale(scale: 1.04)))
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
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: app.showPanel)
        .sheet(item: $app.selectedGame) { game in
            GameDetailView(gameID: game.id)
        }
        .sheet(item: $app.artworkSelection) { selection in
            if let game = library.games.first(where: { $0.id == selection.id }) {
                CoverPickerSheet(game: game, initialSlot: selection.slot)
            }
        }
        .sheet(isPresented: $app.showSettings) { SettingsView() }
        .sheet(isPresented: $app.showAddApp) { AddAppSheet() }
        .sheet(isPresented: $app.showPaywall) { PaywallView() }
        .sheet(isPresented: $app.showSkins) { NavigationStack { SkinPickerView() } }
        .sheet(isPresented: $app.showMapping) {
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
        }
        .fullScreenCover(isPresented: $app.showAddGames) { AddGamesView() }
        .sheet(isPresented: $showWhatsNew) { WhatsNewSheet() }
        .fullScreenCover(isPresented: $showOnboarding) {
            OnboardingView { addGames in
                if addGames { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { app.showAddGames = true } }
            }
        }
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
            // Once per version, after an update: what changed (WhatsNewSheet).
            var screenshots = false
            #if DEBUG
            screenshots = ScreenshotMode.isOn
            #endif
            // First launch of a fresh install: the welcome tour (OnboardingView). Asked before What's New, which records
            // the version silently on a fresh install.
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
