import PhotosUI
import SwiftUI
import TipKit

struct GameDetailView: View {
    let gameID: Game.ID
    @Environment(LibraryStore.self) private var library
    @Environment(CloudSync.self) private var cloudSync
    @Environment(ControllerManager.self) private var pad
    @Environment(MappingStore.self) private var mappings
    @Environment(ProStore.self) private var pro
    @Environment(AppModel.self) private var app
    @Environment(MenuAudio.self) private var menuAudio
    @Environment(\.dismiss) private var dismiss
    @State private var showCoreNotice = false
    @State private var showShortcutHelp = false
    @State private var confirmDelete = false
    @State private var playing: Game?
    @State private var playbackToken = UUID()
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var showPhotoPicker = false
    @State private var coverNote: String?
    @State private var showCoverPicker = false
    @State private var showPreferences = false
    @State private var showSaveFiles = false
    @State private var showSwitchAddOns = false
    @State private var showVitaSystemFiles = false
    @State private var showVitaOptions = false
    /// A protected Vita game being decrypted on the phone before it starts (see `play`).
    @State private var decryption: VitaDecryptionJob?
    @State private var playAfterDecryption = false
    @State private var pickingPS2BIOS = false
    @State private var biosMessage: String?
    @State private var encrypted3DS = false
    @State private var vitaFormatAlert = false
    /// The one-time Texel Pro offer after a few hours of play (PlaySessions).
    @State private var showProOffer = false
    /// An encrypted 3DS game being decrypted on the phone before it starts (see `play`).
    @State private var n3dsDecryption: N3DSDecryptionJob?
    /// Bumped when a BIOS is added, so the screen notices the file the core choice depends on.
    @State private var biosRevision = 0

    private var game: Game? { library.games.first { $0.id == gameID } }

    /// Which artwork leads the game screen: the wide art, the console's box scan, or tall (portrait) art.
    @AppStorage("detail.coverStyle") private var coverStyle = ArtKind.wide.rawValue
    private var coverKind: ArtKind {
        let kind = ArtKind(rawValue: coverStyle) ?? .wide
        return [.wide, .box, .portrait].contains(kind) ? kind : .wide
    }

    @State private var saveCount = 0
    @State private var latestSave: Date?

    var body: some View {
        ZStack {
            AuroraBackground(intensity: 0.7)
            if let game {
                GameBackdrop(game: game)
            }
            if let game {
                GeometryReader { geo in
                    // Landscape gets a side-by-side layout that fits on one screen; portrait keeps the single column.
                    if geo.size.width > geo.size.height && geo.size.width > 600 {
                        landscape(game, size: geo.size)
                    } else {
                        portrait(game)
                    }
                }
            }
        }
        .presentationDragIndicator(.visible)
        // A box scan or tall art the game doesn't have yet is fetched when the player picks that style.
        .task(id: coverStyle) {
            if let game, coverKind != .wide, !game.isDemo { await library.fetchMissingArt(for: game, kinds: [coverKind]) }
        }
        .fullScreenCover(item: $playing, onDismiss: {
            cloudSync.endPlaying(playbackToken)
            CrashReporter.shared.gameEnded()
            // After a good session: a rating; after hours of play, one Pro offer. Never both, never during a game.
            switch PlaySessions.shared.end(reportCount: CrashReporter.shared.reports.count, isPro: pro.isPro) {
            case .rating:
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { PlaySessions.requestRating() }
            case .proOffer:
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { showProOffer = true }
            case .none:
                break
            }
        }) { game in Group {
            Group {
                if ScreenshotMode.isOn {
                    PlayerView(game: game)
                } else if game.system == .nintendoSwitch {
                    SwitchPlayerView(game: game)
                } else if game.system == .wiiu {
                    WiiUPlayerView(game: game)
                } else if game.usesWebPS2Core {
                    PS2WebPlayerView(game: game)
                } else {
                    PlayerView(game: game)
                }
            }
            .gameExternalDisplay()
            // Cleared when the game closes normally; left behind, it becomes a crash report at the next launch.
            .onAppear { CrashReporter.shared.gameStarted(game, file: library.fileURL(for: game)) }
            .onAppear { PlaySessions.shared.begin(reportCount: CrashReporter.shared.reports.count) }
            .onAppear { menuAudio.setGamePlaying(true) }
            .onDisappear { menuAudio.setGamePlaying(false) }
        }.texelEnvironment() }
        .sheet(isPresented: $showProOffer) { Group { PaywallView() }.texelEnvironment() }
        .alert("This Vita game is encrypted", isPresented: $vitaFormatAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Texel plays PS Vita games that are decrypted: a .vpk, or a game folder (with eboot.bin and sce_sys) that has no sce_pfs folder. This copy is encrypted: a PlayStation Store package (.pkg) or a protected dump (a folder with sce_pfs). Decrypt it on your Vita or in Vita3K on a computer and import the decrypted copy. The Vita options below show what this game has.")
        }
        .alert("This 3DS game is encrypted", isPresented: $encrypted3DS) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Add aes_keys.txt in Settings › System files › Nintendo 3DS (the keys dumped from your own 3DS). Texel then decrypts this game on your iPhone, once, and starts it.")
        }
        .sheet(isPresented: $showSaveFiles) { Group {
            if let game { GameSaveFilesView(game: game) }
        }.texelEnvironment() }
        .sheet(isPresented: $showSwitchAddOns) { Group {
            if let game { SwitchAddOnsView(game: game) }
        }.texelEnvironment() }
        .sheet(isPresented: $showPreferences) { Group {
            if let game { GamePreferencesView(game: game) }
        }.texelEnvironment() }
        .sheet(isPresented: $showVitaSystemFiles) { Group {
            NavigationStack {
                VitaSystemSettings()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showVitaSystemFiles = false }
                        }
                    }
            }
        }.texelEnvironment() }
        .sheet(item: $decryption, onDismiss: {
            // The folder no longer has sce_pfs, so Play now starts the game normally.
            if playAfterDecryption { playAfterDecryption = false; play() }
        }) { job in Group {
            VitaDecryptionView(job: job) { decrypted in
                playAfterDecryption = decrypted
                decryption = nil
                if !decrypted { withAnimation { showVitaOptions = true; showCoreNotice = true } }
            }
        }.texelEnvironment() }
        .sheet(item: $n3dsDecryption, onDismiss: {
            // The file is decrypted now (or a .cia became its .cxi), so Play starts the game normally.
            if playAfterDecryption { playAfterDecryption = false; play() }
        }) { job in Group {
            N3DSDecryptionView(job: job) { decrypted in
                if decrypted, let game, let file = job.replacementFile {
                    library.replaceLaunchFile(of: game, with: file.lastPathComponent)
                }
                playAfterDecryption = decrypted
                n3dsDecryption = nil
            }
        }.texelEnvironment() }
        .sheet(isPresented: $showCoverPicker) { Group {
            if let game { CoverPickerSheet(game: game) }
        }.texelEnvironment() }
        .photosPicker(isPresented: $showPhotoPicker, selection: $pickedPhoto, matching: .images)
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let cover = CoverFiles.normalized(data) {
                    library.setArt(cover, kind: .box, for: gameID)
                    coverNote = nil
                }
                pickedPhoto = nil
            }
        }
        .confirmationDialog("Delete this game and its files?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let game { library.delete(game) }
                dismiss()
            }
        }
        .sheet(isPresented: $showShortcutHelp) { Group {
            if let game { ShortcutHelpSheet(game: game) }
        }.texelEnvironment() }
        .onAppear {
            pad.push("detail") { command in
                switch command {
                case .confirm: play()
                case .back: dismiss()
                case .favorite: if let game { library.toggleFavorite(game) }
                default: break
                }
            }
        }
        .onDisappear { pad.pop("detail") }
        #if DEBUG
        .task {
            // Test hook: `-autoPlay` starts the game as soon as its detail screen opens.
            if ProcessInfo.processInfo.arguments.contains("-autoPlay") { play() }
            // Test hook: `-openGameSettings` opens the game's settings (Enhancements, texture packs).
            if ProcessInfo.processInfo.arguments.contains("-openGameSettings") { showPreferences = true }
        }
        #endif
    }

    // MARK: - Layouts

    /// Portrait: the cover on top of the blurred artwork, then the console and title, the details as pills, Play, the
    /// game's settings as a two-by-two grid and the quick actions, so most of it fits on one screen.
    private func portrait(_ game: Game) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GameArtwork(game: game, showsTitle: false, art: coverKind, showsSystemTag: false)
                    .aspectRatio(coverKind.aspectRatio(for: game.system), contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: coverKind == .wide ? 24 : 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: coverKind == .wide ? 24 : 14, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.5), radius: 22, y: 10)
                    // A tall cover keeps a sensible height and sits in the middle.
                    .frame(maxHeight: coverKind == .wide ? nil : 340)
                    .frame(maxWidth: .infinity)
                    // Clear of the sheet's drag handle.
                    .padding(.top, 26)

                titleBlock(game, size: 28)
                detailChips(game)
                playButton
                notices(game)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    if game.system.supportsMapping { controlsMenu(game, height: 56, compact: true) }
                    artworkMenu(game, height: 56, compact: true)
                    if hasSaveFiles(game) { saveFilesButton(height: 56) }
                    if game.system == .nintendoSwitch { switchAddOnsButton(game, height: 56) }
                    settingsButton(height: 56)
                }
                CompatibilityCard(game: game)
                gameTip(game)
                secondaryRow(game)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    /// The console as a pill above the game's title.
    private func titleBlock(_ game: Game, size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // White on the brand colour: the gradient alone as text was too dark on the blurred artwork.
            Text(game.system.name.uppercased())
                .font(.caption.weight(.heavy))
                .tracking(1.2)
                .foregroundStyle(.white)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Theme.brand, in: Capsule())
            Text(game.title)
                .font(Theme.display(size))
                .lineLimit(3)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Landscape: the game's artwork blurred behind everything, the cover and quick actions on the left, and the title,
    /// details, Play and the game's settings on the right, all on one screen.
    private func landscape(_ game: Game, size: CGSize) -> some View {
        let padding: CGFloat = 24, gap: CGFloat = 24
        let wideArt = coverKind == .wide
        // A box or tall cover is as tall as the screen allows above the quick actions; its column stays wide enough
        // for those three buttons.
        let coverAspect = coverKind.aspectRatio(for: game.system)
        let tallHeight = size.height - 32 - 76
        let coverWidth = wideArt ? min((size.width - padding * 2 - gap) * 0.46, 440) : min(tallHeight * coverAspect, 440)
        let artWidth = wideArt ? coverWidth : max(coverWidth, 280)
        let infoWidth = min(size.width - padding * 2 - gap - artWidth, 520)
        return ZStack {
            ScrollView {
                HStack(alignment: .center, spacing: gap) {
                    VStack(spacing: 12) {
                        GameArtwork(game: game, showsTitle: false, art: coverKind, showsSystemTag: false)
                            .aspectRatio(coverAspect, contentMode: .fit)
                            .frame(width: coverWidth)
                            .clipShape(RoundedRectangle(cornerRadius: wideArt ? 22 : 14, style: .continuous))
                            .overlay { RoundedRectangle(cornerRadius: wideArt ? 22 : 14, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1) }
                            .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
                        secondaryRow(game)
                    }
                    .frame(width: artWidth)

                    VStack(alignment: .leading, spacing: 12) {
                        titleBlock(game, size: 26)
                        detailChips(game)
                        playButton
                        notices(game)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                            if game.system.supportsMapping { controlsMenu(game, height: 52, compact: true) }
                            artworkMenu(game, height: 52, compact: true)
                            if hasSaveFiles(game) { saveFilesButton(height: 52) }
                            if game.system == .nintendoSwitch { switchAddOnsButton(game, height: 52) }
                            settingsButton(height: 52)
                        }
                        CompatibilityCard(game: game)
                        gameTip(game)
                    }
                    .frame(width: infoWidth, alignment: .leading)
                }
                .padding(.horizontal, padding)
                .padding(.vertical, 16)
                .frame(width: size.width)
                .frame(minHeight: size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        // A landscape sheet fills the screen and its swipe-down is easy to miss, so it gets a close button.
        .overlay(alignment: .topLeading) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.2), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .padding(.leading, 4)
            .padding(.top, 6)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("detail.close")
        }
    }

    /// Last played, saves, size and date added, as small pills.
    private func detailChips(_ game: Game) -> some View {
        ChipFlow(spacing: 6) {
            chip("clock", game.lastPlayedAt.map { String(format: "Played %@".localized, $0.formatted(.relative(presentation: .named))) } ?? "Not played yet")
            if game.system.supportsSaveStates {
                chip("square.and.arrow.down", saveCount == 0 ? "No saves" : saveCount == 1 ? "1 save" : String(format: "%lld saves".localized, saveCount))
            }
            chip("internaldrive", game.sizeText)
            chip("calendar", String(format: "Added %@".localized, game.addedAt.formatted(.dateTime.month(.abbreviated).day().year())))
        }
        .lineLimit(1)
        .task(id: game.id) {
            let slots = SaveStateStore.slots(for: game.id)
            saveCount = slots.count
            latestSave = slots.first?.date
        }
    }

    private func chip(_ symbol: String, _ text: String) -> some View {
        Label(text.localized, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.white.opacity(0.1), in: Capsule())
            .fixedSize()
    }

    // MARK: - Pieces shared by both layouts

    private var playButton: some View {
        Button(action: play) {
            Label("Play", systemImage: "play.fill")
                .font(Theme.display(18))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(Theme.brand, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("detail.play")
    }

    @ViewBuilder
    private func notices(_ game: Game) -> some View {
        let _ = biosRevision
        if ScreenshotMode.isOn {
            // Invented games need no system files, so their page shows no setup notice.
            EmptyView()
        } else if game.system == .vita, !game.isDemo {
            DisclosureGroup("Vita options", isExpanded: $showVitaOptions) {
                VitaLicenseView(file: library.fileURL(for: game), showLaunchMessage: showCoreNotice)
                Button {
                    showVitaSystemFiles = true
                } label: {
                    Label("Vita settings", systemImage: "slider.horizontal.3")
                }
            }
        } else if game.system == .ps2, LibretroCore.Kind.playStation2 == .play {
            // Version 1.0 plays PS2 games on the BIOS-based core only: without a BIOS the other core is too slow to
            // enjoy (about 10–16 fps in Shadow of the Colossus). Ask for the player's own BIOS right here.
            VStack(alignment: .leading, spacing: 10) {
                Label("PlayStation 2 games need a BIOS from your own console.", systemImage: "cpu")
                    .font(.callout.weight(.semibold))
                Text((biosMessage ?? "Dump it from your PS2 (it's a 4 MB .bin file), then add it here or in Settings → System files.").localized)
                    .font(.footnote).foregroundStyle(.secondary)
                Button { pickingPS2BIOS = true } label: { Label("Add PS2 BIOS…", systemImage: "plus") }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("detail.addPS2BIOS")
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(cornerRadius: 18)
            .fileImporter(isPresented: $pickingPS2BIOS, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty else { return }
                do {
                    try SystemFile.ps2BIOS.install(urls)
                    biosMessage = nil
                    biosRevision += 1
                } catch {
                    biosMessage = error.localizedDescription
                }
            }
        } else if showCoreNotice {
            Text(game.system == .dreamcast
                 ? "Dreamcast support is coming in a Texel update. \(game.title) stays in your library and will play once it arrives."
                 : "The \(game.system.name) core isn't in this build yet. \(game.title) is in your library and will run once it is added.")
                .font(.callout)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassCard(cornerRadius: 18)
        }
    }

    private func hasSaveFiles(_ game: Game) -> Bool {
        game.system != .wiiu && game.system != .nintendoSwitch && !game.usesWebPS2Core
    }

    private func artworkMenu(_ game: Game, height: CGFloat, compact: Bool = false) -> some View {
        Menu {
            Button { findCover(game) } label: { Label("Find artwork automatically", systemImage: "wand.and.stars") }
            Button { showCoverPicker = true } label: { Label("Choose artwork", systemImage: "square.grid.2x2") }
            Picker(selection: $coverStyle) {
                Label("Wide art", systemImage: "rectangle").tag(ArtKind.wide.rawValue)
                Label("Box art", systemImage: "shippingbox").tag(ArtKind.box.rawValue)
                Label("Tall art", systemImage: "rectangle.portrait").tag(ArtKind.portrait.rawValue)
            } label: {
                Label("Cover style", systemImage: "rectangle.portrait.on.rectangle.portrait")
            }
            .pickerStyle(.menu)
            if game.coverUpdatedAt != nil {
                Button(role: .destructive) { library.removeArt(for: game) } label: { Label("Remove artwork", systemImage: "trash") }
            }
        } label: {
            if compact {
                compactCell("Artwork", "photo.on.rectangle", value: coverNote ?? (game.coverUpdatedAt == nil ? "None" : "Set"), height: height)
            } else {
            HStack {
                Label("Artwork", systemImage: "photo.on.rectangle")
                Spacer()
                Text((coverNote ?? (game.coverUpdatedAt == nil ? "None" : "Set")).localized).foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(height: height)
            .glassCard(cornerRadius: 18)
            }
        }
    }

    /// A two-line menu cell for the landscape grid: icon, title, and the current choice underneath.
    private func compactCell(_ title: String, _ symbol: String, value: String, pro showsPro: Bool = false, height: CGFloat) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title.localized).font(.subheadline.weight(.semibold))
                Text(value.localized).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            // The Pro badge takes the chevron's corner, so the current choice isn't cut short.
            if showsPro {
                ProBadge().scaleEffect(0.85, anchor: .trailing).fixedSize()
            } else {
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(height: height)
        .glassCard(cornerRadius: 16)
    }

    private func controlsMenu(_ game: Game, height: CGFloat, compact: Bool = false) -> some View {
        Menu {
            Button("Use the \(game.system.name) profile") { mappings.setChoice(nil, for: game) }
            ForEach(mappings.profiles(for: game.system)) { profile in
                Button(profile.name) {
                    if pro.isPro { mappings.setChoice(profile, for: game) } else { app.showPaywall = true }
                }
            }
        } label: {
            if compact {
                compactCell("Controls", "gamecontroller", value: mappings.active(for: game, isPro: pro.isPro)?.name ?? "Standard",
                            pro: !pro.isPro, height: height)
            } else {
            HStack {
                Label("Controls", systemImage: "gamecontroller")
                Spacer()
                if !pro.isPro { ProBadge() }
                Text(mappings.active(for: game, isPro: pro.isPro)?.name ?? "Standard").foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(height: height)
            .glassCard(cornerRadius: 18)
            }
        }
    }

    private func saveFilesButton(height: CGFloat) -> some View {
        Button { showSaveFiles = true } label: {
            Label("Save files", systemImage: "externaldrive")
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .padding(.horizontal, 16)
                .glassCard(cornerRadius: 18)
        }
    }

    /// One tip at a time on a game's page (TexelTips): first where save files are (for consoles that have them), then
    /// Hold sideways for the DS on the iPhone Duo, otherwise playing on a TV.
    @ViewBuilder
    private func gameTip(_ game: Game) -> some View {
        if hasSaveFiles(game), SaveFilesTip().shouldDisplay {
            TipView(SaveFilesTip()).tipBackground(.white.opacity(0.08))
        } else if game.system == .nds && FoldingPhone.isCurrent {
            TipView(SidewaysTip()).tipBackground(.white.opacity(0.08))
        } else {
            TipView(TVTip()).tipBackground(.white.opacity(0.08))
        }
    }

    /// A Switch game's update and DLC: what is installed, and the sheet to remove them.
    private func switchAddOnsButton(_ game: Game, height: CGFloat) -> some View {
        let base = SwitchPackage.titleID(of: library.fileURL(for: game)).map { $0 & ~0x1FFF }
        let hasUpdate = base.flatMap { SwitchPackage.installedUpdate(forGame: $0) } != nil
        let addOns = base.map { SwitchPackage.installedAddOns(forGame: $0).count } ?? 0
        var parts: [String] = []
        if hasUpdate { parts.append("Update".localized) }
        if addOns > 0 { parts.append(String(format: "%lld DLC".localized, addOns)) }
        return Button { showSwitchAddOns = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle")
                VStack(alignment: .leading, spacing: 1) {
                    Text("Updates and DLC").lineLimit(1).minimumScaleFactor(0.8)
                    Text(verbatim: parts.isEmpty ? "None".localized : parts.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .padding(.horizontal, 16)
            .glassCard(cornerRadius: 18)
        }
        .accessibilityIdentifier("game.switchAddOns")
        .id(showSwitchAddOns) // read the installed state again after the sheet closes
    }

    private func settingsButton(height: CGFloat) -> some View {
        Button { showPreferences = true } label: {
            Label("Game settings", systemImage: "slider.horizontal.3")
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .padding(.horizontal, 16)
                .glassCard(cornerRadius: 18)
        }
    }

    private func secondaryRow(_ game: Game) -> some View {
        HStack(spacing: 12) {
            secondary(game.isFavorite ? "Favorited" : "Favorite", game.isFavorite ? "star.fill" : "star") {
                library.toggleFavorite(game)
            }
            secondary("Home Screen", "plus.app") { showShortcutHelp = true }
            secondary("Delete", "trash") { confirmDelete = true }
        }
    }

    private func findCover(_ game: Game) {
        coverNote = "Searching"
        Task {
            let found = await library.fetchArt(for: game)
            coverNote = found > 0 ? nil : "No match"
        }
    }

    private func play() {
        guard let game else { return }
        if ScreenshotMode.isOn {
            // Prepared pictures play for any console: no core, BIOS or system files needed.
            playing = game
            return
        }
        let hasCore = LibretroCore.Kind.forSystem(game.system) != nil || (game.system == .wiiu && CemuCore.isInstalled) || (game.system == .nintendoSwitch && SwitchCore.isInstalled)
        // PS2 needs the player's BIOS in this version (see `notices`): the button doesn't start the slow core.
        #if DEBUG
        let allowsSlowPS2 = ProcessInfo.processInfo.arguments.contains("-allowPS2WithoutBIOS")
        #else
        let allowsSlowPS2 = false
        #endif
        if game.system == .ps2, LibretroCore.Kind.playStation2 == .play, !allowsSlowPS2 {
            biosMessage = "Add your PS2 BIOS to play this game. It's a 4 MB .bin file dumped from your own PS2."
            return
        }
        // Texel's 3DS engine can't open encrypted games: with the player's keys Texel decrypts the game here, once, then
        // starts it; without them it explains how to add them.
        // A .cia whose .cxi was finished just before Texel closed: point the library at the .cxi.
        if game.system == .n3ds, let program = N3DSDecryption.finishedProgram(for: library.fileURL(for: game)) {
            library.replaceLaunchFile(of: game, with: program.lastPathComponent)
        }
        if game.system == .n3ds, N3DSDecryption.needsDecryption(library.fileURL(for: game)) {
            if let job = N3DSDecryptionJob.prepare(launchFile: library.fileURL(for: game), title: game.title) {
                job.start()
                n3dsDecryption = job
            } else {
                encrypted3DS = true
            }
            return
        }
        if game.system == .vita, VitaContent.needsInstaller(library.fileURL(for: game)) {
            // A protected folder with its license and the player's keys is decrypted here, then starts. Anything
            // else (a .pkg, no license, no keys) opens the Vita options, which say what's missing.
            if let job = VitaDecryptionJob.prepare(launchFile: library.fileURL(for: game), title: game.title) {
                job.start()
                decryption = job
            } else {
                vitaFormatAlert = true
                withAnimation { showVitaOptions = true; showCoreNotice = true }
            }
            return
        }
        // Only a game that actually starts counts as played (not a Dreamcast game waiting for its core, or a demo).
        if game.system != .vita, hasCore, !game.isDemo { library.markPlayed(game) }
        if hasCore, !game.isDemo {
            cloudSync.beginPlaying(playbackToken)
            playing = game
            return
        }
        withAnimation { showCoreNotice = true }
    }

    private func secondary(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
                Text(title.localized).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 64)
            .glassCard(cornerRadius: 18)
        }
        .buttonStyle(.plain)
    }
}

/// Explains how to put one game on the Home Screen with its own picture, using the Shortcuts app.
private struct ShortcutHelpSheet: View {
    let game: Game
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    private var link: String { "texel://game/\(game.id.uuidString)" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Open Shortcuts and create a new shortcut.", systemImage: "1.circle.fill")
                    Label("Add the Texel action Open Game and choose \(game.title).", systemImage: "2.circle.fill")
                    Label("Tap Share, then Add to Home Screen. Pick a name and your own image there.", systemImage: "3.circle.fill")
                } footer: {
                    Text("The icon opens \(game.title) directly.")
                }
                Section("Direct link") {
                    Text(link).font(Theme.mono(12)).textSelection(.enabled)
                    Button("Copy link") { UIPasteboard.general.string = link }
                }
                Section {
                    Button("Open Shortcuts") {
                        if let url = URL(string: "shortcuts://create-shortcut") { openURL(url) }
                    }
                }
            }
            .navigationTitle("Add to Home Screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The game's artwork, blurred, behind the whole page, edge to edge.
private struct GameBackdrop: View {
    let game: Game

    var body: some View {
        GeometryReader { geo in
            // Oversized so the blur's soft edges fall off screen whatever the artwork's own shape.
            GameArtwork(game: game, showsTitle: false, art: .wide)
                .frame(width: geo.size.width * 1.6, height: geo.size.height * 1.6)
                .blur(radius: 44)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .opacity(0.55)
        .overlay(LinearGradient(colors: [.black.opacity(0.25), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
        .clipped()
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Lays chips out left to right and wraps to a new line when the row is full.
private struct ChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].items.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].items.isEmpty {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append(index)
            rows[rows.count - 1] = row
        }
        return rows
    }
}
