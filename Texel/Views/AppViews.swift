import SwiftUI

/// An App Store icon with the system's rounded-square shape and a lettered placeholder while it loads.
struct AppIconView: View {
    let app: StoreApp
    var size: CGFloat = 64

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        AsyncImage(url: app.artworkURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Theme.brand
                    Text(String(app.name.prefix(1)))
                        .font(Theme.display(size * 0.42))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.14)))
    }
}

/// Search the App Store for a game and pin it to the launcher.
struct AddAppSheet: View {
    @Environment(LauncherStore.self) private var launcher
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [StoreApp] = []
    @State private var isSearching = false
    @State private var searched = false

    var body: some View {
        NavigationStack {
            List {
                if results.isEmpty && !isSearching {
                    Section {
                        Text(searched
                            ? "No games matched. Check the spelling or try the developer's name."
                            : "Search for a game you have installed and pin it. Texel opens it from the launcher.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                ForEach(results) { app in
                    HStack(spacing: 12) {
                        AppIconView(app: app, size: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).font(.headline).lineLimit(1)
                            Text(app.developer).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button(launcher.isPinned(app) ? "Pinned" : "Pin") { launcher.togglePin(app) }
                            .buttonStyle(.bordered)
                            .tint(launcher.isPinned(app) ? .secondary : Theme.v)
                    }
                }
            }
            .overlay { if isSearching { ProgressView() } }
            .softScrollEdges()
            .navigationTitle("Add an iOS game")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Game name")
            .onSubmit(of: .search) { runSearch() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func runSearch() {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return }
        isSearching = true
        Task {
            results = await launcher.search(term)
            isSearching = false
            searched = true
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var coverStatus: String?
    @State private var showPaywall = false
    @State private var paywallHighlight: ProFeature?
    @Environment(ProStore.self) private var pro
    @AppStorage(PadHaptics.preference) private var controlHaptics = true
    @AppStorage("showClockInGame") private var showClockInGame = false
    @AppStorage(FrameRate.showKey) private var showFrameRate = false
    @AppStorage(PerformanceProfile.preferenceKey) private var performanceProfile = PerformanceProfile.balanced
    /// Empty is Automatic: the iPhone's language.
    @AppStorage(GameLanguage.preferenceKey) private var gameLanguage = ""
    @AppStorage(SwitchPlayerName.key) private var switchPlayerName = ""
    @AppStorage(ScreenEffect.handheldPreferenceKey) private var handheldEffect = ScreenEffect.none
    @AppStorage(ScreenEffect.tvPreferenceKey) private var tvEffect = ScreenEffect.none
    @State private var searchingCovers = false
    @State private var showOnboarding = false

    var body: some View {
        @Bindable var app = app
        NavigationStack {
            Form {
                Section {
                    Button { showPaywall = true } label: {
                        HStack {
                            Label("Texel Pro", systemImage: "sparkles")
                            Spacer()
                            Text(pro.isPro ? "Active" : "See plans").foregroundStyle(.secondary)
                        }
                    }
                    #if DEBUG && TEXEL_PRO_PREVIEW
                    Toggle("Unlock Pro for testing", isOn: Bindable(pro).previewUnlock)
                    #endif
                }
                Section {
                    Picker("Home layout", selection: $app.layoutMode) {
                        ForEach(AppModel.LayoutMode.allCases) { Text($0.label.localized).tag($0) }
                    }
                } footer: {
                    Text("Automatic switches to the grid when a controller connects and back to touch when it disconnects.")
                }
                Section {
                    Button {
                        searchingCovers = true
                        coverStatus = nil
                        Task {
                            let found = await library.findMissingArt()
                            coverStatus = found == 0 ? "Nothing new found" : found == 1 ? "Updated 1 game" : String(format: "Updated %lld games".localized, found)
                            searchingCovers = false
                        }
                    } label: {
                        HStack {
                            Text("Find missing artwork")
                            Spacer()
                            if searchingCovers { ProgressView() } else if let coverStatus { Text(coverStatus.localized).foregroundStyle(.secondary) }
                        }
                    }
                    .disabled(searchingCovers)
                    Button {
                        searchingCovers = true
                        coverStatus = nil
                        Task {
                            let found = await library.refreshAllArt()
                            coverStatus = String(format: "Updated %lld of %lld".localized, found, library.games.count)
                            searchingCovers = false
                        }
                    } label: {
                        Text("Fetch all artwork again")
                    }
                    .disabled(searchingCovers)
                } header: {
                    Text("Artwork")
                } footer: {
                    Text("Each game keeps wide art for an upright phone, portrait art for landscape grids, and its console's box scan for when one system is selected.")
                }
                Section {
                    NavigationLink { CloudSyncView() } label: { Label("Cloud Sync", systemImage: "icloud") }
                }
                Section {
                    Button { showOnboarding = true } label: { Label("Welcome tour", systemImage: "hand.wave") }
                        .accessibilityIdentifier("settings.welcomeTour")
                    NavigationLink { AddingGamesGuide() } label: { Label("Adding games", systemImage: "questionmark.circle") }
                        .accessibilityIdentifier("settings.addingGames")
                    NavigationLink { SystemFilesView() } label: { Label("System files", systemImage: "key") }
                        .accessibilityIdentifier("settings.systemFiles")
                    NavigationLink { VitaSystemSettings() } label: { Label("PlayStation Vita", systemImage: "gamecontroller") }
                } footer: {
                    Text("Keys, BIOS and firmware from your own consoles. Most games don't need them.")
                }
                Section {
                    NavigationLink { SkinPickerView() } label: { Label("Controller skins", systemImage: "paintpalette") }
                    Toggle("Touch control haptics", isOn: $controlHaptics)
                    NavigationLink { MappingListView() } label: { Label("Controller mapping", systemImage: "gamecontroller") }
                }
                Section {
                    Picker("Performance profile", selection: $performanceProfile) {
                        ForEach(PerformanceProfile.allCases) { profile in
                            // Quality raises the resolution on PS2, 3DS, PSP, GameCube and Wii: part of Texel Pro.
                            let locked = profile == .quality && !HighResolution.allowed(isPro: pro.isPro)
                            Text(locked ? profile.title.localized + " · Pro" : profile.title.localized).tag(profile)
                        }
                    }
                    .accessibilityIdentifier("settings.performanceProfile")
                    .onChange(of: performanceProfile) { _, profile in
                        guard profile == .quality, !HighResolution.allowed(isPro: pro.isPro) else { return }
                        performanceProfile = .balanced
                        paywallHighlight = .resolution
                        showPaywall = true
                    }
                } footer: {
                    Text(verbatim: performanceProfile.summary.localized + " "
                         + "Applies to GameCube, Wii, 3DS, Nintendo 64, PSP and PS2 games the next time you start one. Each game can choose its own in its settings.".localized)
                }
                Section {
                    Picker("Game language", selection: $gameLanguage) {
                        Text(String(format: "Automatic (%@)".localized, GameLanguage.automatic().title)).tag("")
                        ForEach(GameLanguage.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
                    }
                    .accessibilityIdentifier("settings.gameLanguage")
                } footer: {
                    Text("The language consoles tell games to use, where both offer it (DS, 3DS, GameCube, Wii, Wii U, Switch, PSP, Vita, Dreamcast). Automatic follows your iPhone's language. Each game can choose its own in its settings.")
                }
                Section {
                    LabeledContent("Player name") {
                        TextField("Player name", text: $switchPlayerName, prompt: Text(verbatim: SwitchPlayerName.fallback))
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onChange(of: switchPlayerName) { _, value in
                                let limited = SwitchPlayerName.limited(value)
                                if limited != value { switchPlayerName = limited }
                            }
                            .accessibilityIdentifier("settings.switchPlayerName")
                    }
                } footer: {
                    Text("The name Nintendo Switch games call you, up to 10 characters. A change applies the next time you start a game, and your saves stay.")
                }
                Section {
                    Picker("Handhelds", selection: $handheldEffect) {
                        ForEach(ScreenEffect.allCases) { Text($0.title.localized).tag($0) }
                    }
                    .accessibilityIdentifier("settings.screenEffect.handheld")
                    Picker("TV consoles", selection: $tvEffect) {
                        ForEach(ScreenEffect.allCases) { Text($0.title.localized).tag($0) }
                    }
                    .accessibilityIdentifier("settings.screenEffect.tv")
                } header: {
                    Text("Screen effect")
                } footer: {
                    Text("LCD grid shows the lines between a handheld screen's pixels; CRT adds a tube TV's scanlines, colour mask, glow and curve; Scanlines is a lighter CRT look. Handhelds are Game Boy, Game Boy Color, Game Boy Advance, DS and PSP; TV consoles are NES, Super NES, Genesis, Nintendo 64 and PlayStation. Each game can choose its own in its settings.")
                }
                Section {
                    DualScreenPicker(system: .nds)
                    DualScreenPicker(system: .n3ds)
                }
                Section {
                    Toggle("Show the time while playing", isOn: $showClockInGame)
                    Toggle("Show the frame rate while playing", isOn: $showFrameRate)
                } footer: {
                    Text("A faint clock and a frames-per-second counter in the corner of the game screen. Most games run at 60 or 30 fps when at full speed.")
                }
                ContactDeveloperSection()
                TipJarSection()
                Section("Controller") {
                    LabeledContent("Move", value: "D-pad or left stick")
                    LabeledContent("Open", value: "A")
                    LabeledContent("Back", value: "B")
                    LabeledContent("Favorite", value: "Y")
                    LabeledContent("Switch tab", value: "L1 / R1")
                    LabeledContent("Quick menu", value: "Menu")
                }
                Section {
                    LabeledContent("Archives", value: "ZIP, 7z, RAR, tar, gzip, xz, bzip2")
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                    NavigationLink { LicensesView() } label: {
                        Label("Open-source licenses", systemImage: "doc.text")
                    }
                    .accessibilityIdentifier("settings.licenses")
                } header: {
                    Text("About")
                } footer: {
                    Text("Texel plays games you own. Add files from the Files app or open an archive with Texel.")
                }
            }
            .sheet(isPresented: $showPaywall, onDismiss: { paywallHighlight = nil }) { Group { PaywallView(highlight: paywallHighlight) }.texelEnvironment() }
            .fullScreenCover(isPresented: $showOnboarding) { Group {
                OnboardingView { addGames in
                    guard addGames else { return }
                    // Add games opens from the library, so Settings closes first.
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { app.showAddGames = true }
                }
            }.texelEnvironment() }
            .softScrollEdges()
            .accessibilityIdentifier("settings.form")
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// Sets up one-tap launching for a pinned iOS game. iOS will not let Texel open another app by itself,
/// but it will run a shortcut by name, and a shortcut can open any app.
struct DirectLaunchSheet: View {
    let app: StoreApp
    @Environment(LauncherStore.self) private var launcher
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var name = ""
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        AppIconView(app: app, size: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).font(.headline)
                            Text("Open it from Texel in one tap").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    Label("In Shortcuts, tap + to make a new shortcut.", systemImage: "1.circle.fill")
                    Label("Add the action Open App and choose \(app.name).", systemImage: "2.circle.fill")
                    Label("Rename the shortcut to the exact name below.", systemImage: "3.circle.fill")
                    Button("Open Shortcuts") {
                        if let url = URL(string: "shortcuts://create-shortcut") { openURL(url) }
                    }
                } header: {
                    Text("One-time setup")
                }
                Section {
                    TextField("Shortcut name", text: $name)
                        .autocorrectionDisabled()
                    Button(copied ? "Copied" : "Copy name") {
                        UIPasteboard.general.string = name
                        copied = true
                    }
                    Button("Test") {
                        if let url = StoreOpener.shortcutURL(named: name) { openURL(url) }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: {
                    Text("Shortcut name")
                } footer: {
                    Text("Test runs the shortcut. If Shortcuts says it can't find it, the names don't match.")
                }
                if app.shortcutName != nil {
                    Section {
                        Button("Remove direct launch", role: .destructive) {
                            launcher.setShortcut(nil, for: app)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("Direct launch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        launcher.setShortcut(name, for: app)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { name = app.shortcutName ?? String(format: "Open %@".localized, app.name) }
        }
    }
}
