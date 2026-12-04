import SwiftUI

/// The touch layout: an iOS-style library with search, carousels and a cover grid.
/// In landscape (compact height) it drops the large title and packs headers onto one line so covers get the room.
struct HomeView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    @Environment(LauncherStore.self) private var launcher
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var query = ""
    @State private var system: GameSystem?
    @State private var directLaunchApp: StoreApp?
    @State private var barSearching = false
    /// Jump back in: the game in front, and the row's width (for the card size and the room after the last game).
    @State private var quickScrolled: UUID?
    @State private var quickRowWidth: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var barSearchFocused: Bool

    private var games: [Game] { library.games(in: system, matching: query) }
    private var compact: Bool { verticalSizeClass == .compact }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: compact ? 18 : 26) {
                        if !compact {
                            Text("Library")
                                .font(Theme.display(34))
                                .padding(.horizontal, 20)
                                .padding(.bottom, -12)
                                .accessibilityAddTraits(.isHeader)
                        }
                        if library.games.isEmpty {
                            emptyLibrary
                        } else {
                            if query.isEmpty {
                                let height = compact ? min(104, max(76, geometry.size.height * 0.31))
                                                     : min(174, max(98, geometry.size.width * 0.215))
                                quickPlayShelf(height: height)
                            }
                            emulated
                        }
                        if query.isEmpty {
                            pinnedApps
                            curated
                        }
                    }
                    .padding(.top, compact ? 4 : 0)
                    .padding(.bottom, compact ? 24 : 40)
                }
                .softScrollEdges()
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .background { AuroraBackground() }
            // The title lives in the page, not the bar: with four buttons the bar has no room for it once it collapses.
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .uprightSearch(text: $query, enabled: !compact)
            .toolbar {
                logoItem
                filterItem
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if compact {
                        // Landscape has no room for a search field under the bar, so search opens in the bar itself.
                        Button {
                            barSearching.toggle()
                            if !barSearching { query = "" }
                        } label: { Image(systemName: barSearching ? "xmark" : "magnifyingglass") }
                            .accessibilityLabel(barSearching ? "Close search" : "Search")
                    }
                    Button { app.layoutMode = .grid } label: { Image(systemName: "square.grid.2x2") }
                        .accessibilityLabel("Switch to grid layout")
                    Button { app.showPanel = true } label: { Image(systemName: "slider.horizontal.3") }
                        .accessibilityLabel("Quick menu")
                    Menu {
                        Button { app.showAddGames = true } label: { Label("Add games", systemImage: "tray.and.arrow.down") }
                        Button { app.showAddApp = true } label: { Label("Add an iOS game", systemImage: "app.badge") }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add")
                    Button { app.showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            // White reads on every part of the gradient; the mint accent does not.
            .tint(.white)
        }
        .sheet(item: $directLaunchApp) { item in Group { DirectLaunchSheet(app: item) }.texelEnvironment() }
    }

    private var logo: some View {
        HStack(spacing: 7) {
            TexelMark().frame(width: 28, height: 28)
            Text("texel").font(Theme.display(21)).foregroundStyle(.white)
        }
        .fixedSize()
        .shadow(color: .black.opacity(0.35), radius: 6, y: 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Texel")
        .accessibilityAddTraits(.isHeader)
    }

    /// The logo is a label, not a control, so it sits in the bar without the glass capsule buttons get.
    @ToolbarContentBuilder
    private var logoItem: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarLeading) { logo }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) { logo }
        }
    }

    /// The system filters, shown in the middle of the navigation bar in landscape.
    @ViewBuilder
    private var barFilters: some View {
        if compact && !library.games.isEmpty {
            if barSearching {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.7))
                    TextField("Search your games", text: $query)
                        .focused($barSearchFocused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: 420, minHeight: 36)
                .background(.white.opacity(0.14), in: Capsule())
                .onAppear { barSearchFocused = true }
            } else {
                systemChips.frame(maxWidth: 420)
            }
        }
    }

    @ToolbarContentBuilder
    private var filterItem: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .principal) { barFilters }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .principal) { barFilters }
        }
    }

    /// Which artwork the game grid shows, its tile shape and the narrowest a tile may be.
    /// One system selected: that console's box scans. Otherwise wide art upright and portrait art in landscape.
    private var gridArt: (kind: ArtKind, aspect: CGFloat, minWidth: CGFloat) {
        if let system { return (.box, system.boxAspect, compact ? 112 : 150) }
        if compact { return (.portrait, ArtKind.portrait.aspectRatio(), 104) }
        return (.wide, ArtKind.wide.aspectRatio(), 150)
    }

    // MARK: Sections

    private func header(_ title: String, _ subtitle: String? = nil) -> some View {
        Group {
            if compact {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(title.localized).font(Theme.display(20))
                    if let subtitle { Text(subtitle.localized).font(.subheadline).foregroundStyle(.secondary) }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title.localized).font(Theme.display(22))
                    if let subtitle { Text(subtitle.localized).font(.subheadline).foregroundStyle(.secondary) }
                }
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 20)
    }

    private var emptyLibrary: some View {
        VStack(alignment: .leading, spacing: 16) {
            TexelMark().frame(width: 64, height: 64)
            Text("Add your first game").font(Theme.display(26))
            Text("Pick game files, archives or a whole folder. Texel unpacks them, sorts each game by system and finds its cover.")
                .font(.callout).foregroundStyle(.secondary)
            Button { app.showAddGames = true } label: {
                Label("Add games", systemImage: "tray.and.arrow.down")
                    .font(Theme.display(17))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Theme.brand, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(22)
        .frame(maxWidth: 560, alignment: .leading)
        .glassCard(cornerRadius: 28)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func quickPlayShelf(height: CGFloat) -> some View {
        let picks = library.quickPlayGames(in: system)
        if let first = picks.first {
            // Every game gets a wide card. The one in front nearly fills the row and the next peeks in, so each game is
            // shown big. Swiping pages one game at a time; the cards only scale and dim (no layout change), so the row
            // scrolls natively and the incoming card grows with the finger.
            let aspect = ArtKind.wide.aspectRatio()
            // Nearly the row's width in portrait; on short landscape screens the cards stay close to the row's usual height.
            let cardWidth = max(160, min(quickRowWidth - 20 - 56, height * (compact ? 1.15 : 1.7) * aspect))
            let cardHeight = cardWidth / aspect
            let current = quickScrolled ?? first.id
            VStack(alignment: .leading, spacing: compact ? 7 : 10) {
                header(first.lastPlayedAt == nil ? "Quick play" : "Jump back in")
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, -14)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(picks) { game in
                            quickPlayCard(game, current: game.id == current, width: cardWidth, height: cardHeight)
                                .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                                    content
                                        .scaleEffect(phase.isIdentity || reduceMotion ? 1 : 0.88, anchor: .center)
                                        .opacity(phase.isIdentity ? 1 : 0.55)
                                }
                        }
                    }
                    .scrollTargetLayout()
                    // Room above and below for the front card's glow.
                    .padding(.vertical, 14)
                }
                .scrollClipDisabled()
                .scrollPosition(id: $quickScrolled, anchor: .leading)
                .contentMargins(.leading, 20, for: .scrollContent)
                // Room after the last game so it can come to the front like the others.
                .contentMargins(.trailing, max(20, quickRowWidth - cardWidth - 20), for: .scrollContent)
                .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
                .scrollIndicators(.hidden)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { quickRowWidth = $0 }
                .accessibilityIdentifier("quickPlayShelf")
                .id(first.id)
                .onChange(of: first.id) { quickScrolled = nil }
            }
        }
    }

    /// A tap on the card in front opens the game; a tap on the peeking one brings it to the front.
    private func quickPlayCard(_ game: Game, current: Bool, width: CGFloat, height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            if current {
                app.selectedGame = game
            } else {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.3)) { quickScrolled = game.id }
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                GameArtwork(game: game, showsTitle: false, art: .wide, isMixedGrid: true)
                    .frame(width: width, height: height)
                    .clipShape(shape)
                    // The card in front wears the controller view's focus ring: the brand gradient and a soft glow.
                    .overlay { shape.strokeBorder(current ? AnyShapeStyle(Theme.brand) : AnyShapeStyle(.white.opacity(0.16)),
                                                  lineWidth: current ? 3 : 0.5) }
                    .shadow(color: Theme.u.opacity(current ? 0.6 : 0), radius: 18, y: 6)
                    .animation(.easeOut(duration: 0.25), value: current)
                HStack(spacing: 5) {
                    Image(systemName: "play.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Theme.brand)
                        .opacity(current ? 1 : 0)
                    Text(game.title)
                        .font(.system(.caption, design: .rounded, weight: .bold))
                        .lineLimit(1)
                    Text(game.system.tag)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 2)
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(game.title), \(game.system.name)")
        .accessibilityHint(current ? "Opens the game" : "Brings the game to the front")
        .accessibilityIdentifier("quickPlay.\(game.id.uuidString)")
        .contextMenu { ChangeArtworkButton(game: game, slot: .wide) }
        .task { library.prepareGridArt(for: game, preferring: .wide) }
    }

    private var systemChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("All", selected: system == nil) { system = nil }
                ForEach(library.systemsInLibrary) { item in
                    chip(item.tag, selected: system == item) { system = item }
                }
            }
            .padding(.horizontal, compact ? 0 : 20)
        }
        .scrollIndicators(.hidden)
    }

    private var emulated: some View {
        let subtitle = String(format: "%lld across %lld systems".localized, library.games.count, library.systemsInLibrary.count)
        return VStack(alignment: .leading, spacing: 14) {
            if compact {
                header(system?.name ?? "All games", "\(games.count)")
            } else {
                header("Your games", subtitle)
                systemChips
            }

            if games.isEmpty {
                Text(query.isEmpty ? "No games for this system yet." : "No games match \"\(query)\".")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }

            gameGrid.padding(.horizontal, 20)
        }
    }

    private var gameGrid: some View {
        let art = gridArt
        let mixed = system == nil
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let columns = [GridItem(.adaptive(minimum: art.minWidth, maximum: art.kind == .wide ? 320 : 230), spacing: 14)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            ForEach(games) { game in
                Button { app.selectedGame = game } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        GameArtwork(game: game, showsTitle: !mixed, art: art.kind, isMixedGrid: mixed)
                            .aspectRatio(art.aspect, contentMode: .fit)
                            .clipShape(shape)
                            .overlay { if mixed { shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5) } }
                        if mixed {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(game.title)
                                    .font(.system(.caption, design: .rounded, weight: .semibold))
                                    .lineLimit(2, reservesSpace: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(game.system.tag)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 2)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(game.title), \(game.system.name)")
                .task(id: art.kind) { if mixed { library.prepareGridArt(for: game, preferring: art.kind) } }
                .contextMenu {
                    ChangeArtworkButton(game: game, slot: art.kind)
                    Button { library.toggleFavorite(game) } label: {
                        Label(game.isFavorite ? "Remove favorite" : "Favorite", systemImage: "star")
                    }
                    Menu("Change system") {
                        ForEach(GameSystem.allCases) { item in
                            Button(item.name) { library.setSystem(item, for: game) }
                        }
                    }
                    Button(role: .destructive) { library.delete(game) } label: { Label("Delete", systemImage: "trash") }
                }
            }
        }
    }

    private var pinnedApps: some View {
        VStack(alignment: .leading, spacing: 12) {
            header(String(format: "On this %@".localized, UIDevice.current.model), "iOS games you pinned")
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(launcher.pinned) { item in
                        Button { StoreOpener.open(item) } label: {
                            VStack(spacing: 8) {
                                AppIconView(app: item, size: 76)
                                    .overlay(alignment: .bottomTrailing) {
                                        if item.shortcutName != nil {
                                            Image(systemName: "bolt.fill")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(.black)
                                                .frame(width: 20, height: 20)
                                                .background(Theme.v, in: Circle())
                                                .offset(x: 4, y: 4)
                                                .accessibilityLabel("Opens directly")
                                        }
                                    }
                                Text(item.name).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                            }
                            .frame(width: 84)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button { directLaunchApp = item } label: {
                                Label(item.shortcutName == nil ? "Set up direct launch" : "Edit direct launch", systemImage: "bolt")
                            }
                            Button { StoreOpener.openStorePage(item) } label: { Label("View in App Store", systemImage: "bag") }
                            Button(role: .destructive) { launcher.togglePin(item) } label: { Label("Unpin", systemImage: "pin.slash") }
                        }
                    }
                    Button { app.showAddApp = true } label: {
                        VStack(spacing: 8) {
                            Image(systemName: "plus")
                                .font(.system(size: 24, weight: .semibold))
                                .frame(width: 76, height: 76)
                                .glassCard(cornerRadius: 17)
                            Text("Add game").font(.caption)
                        }
                        .frame(width: 84)
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var curated: some View {
        VStack(alignment: .leading, spacing: 12) {
            header(String(format: "Great on %@".localized, UIDevice.current.model), "Texel's picks from the App Store")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 0) {
                ForEach(launcher.curated) { item in
                    HStack(spacing: 12) {
                        AppIconView(app: item, size: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).font(.headline).lineLimit(1)
                            Text(item.blurb ?? item.genre).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        Button { launcher.togglePin(item) } label: {
                            Image(systemName: launcher.isPinned(item) ? "pin.fill" : "pin")
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(launcher.isPinned(item) ? Theme.v : .secondary)
                        .accessibilityLabel(launcher.isPinned(item) ? "Unpin \(item.name)" : "Pin \(item.name)")
                        Button("View") { StoreOpener.openStorePage(item) }
                            .font(.system(size: 14, weight: .bold))
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                    }
                    .padding(.vertical, 10)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .glassCard(cornerRadius: 24)
            .padding(.horizontal, 20)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title.localized)
                .font(Theme.mono(13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background {
                    if selected {
                        Capsule().fill(Theme.brand)
                    } else {
                        Capsule().fill(.white.opacity(0.12))
                    }
                }
        }
        .buttonStyle(.plain)
    }
}

private extension View {
    /// The standard search field, used when the phone is upright. Landscape searches from the bar instead.
    @ViewBuilder
    func uprightSearch(text: Binding<String>, enabled: Bool) -> some View {
        if enabled {
            self.searchable(text: text, prompt: "Search your games")
        } else {
            self
        }
    }
}
