import Observation
import SwiftUI

/// The controller layout: one full-screen grid where focus moves with the d-pad and everything is reachable from buttons.
struct ConsoleGridView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryStore.self) private var library
    @Environment(LauncherStore.self) private var launcher
    @Environment(ControllerManager.self) private var pad
    @State private var model = GridModel()

    enum Tab: Hashable {
        case all, ios, system(GameSystem)

        var title: String {
            switch self {
            case .all: "All"
            case .ios: "iOS"
            case .system(let system): system.tag
            }
        }
    }

    enum Item: Identifiable, Hashable {
        case game(Game), app(StoreApp), add

        var id: String {
            switch self {
            case .game(let game): "game-\(game.id)"
            case .app(let app): "app-\(app.id)"
            case .add: "add"
            }
        }
    }

    @Observable
    final class GridModel {
        var focus = 0
        var tabIndex = 0
        var columns = 4
        /// One sideways-scrolling row: up and down have nowhere to go.
        var shelf = false
    }

    private var tabs: [Tab] {
        [.all, .ios] + library.systemsInLibrary.map(Tab.system)
    }

    private var tab: Tab { tabs[min(model.tabIndex, tabs.count - 1)] }

    private var items: [Item] {
        switch tab {
        case .all:
            return library.games(in: nil).map(Item.game) + launcher.pinned.map(Item.app) + [.add]
        case .ios:
            let pinnedIDs = Set(launcher.pinned.map(\.id))
            return launcher.pinned.map(Item.app)
                + launcher.curated.filter { !pinnedIDs.contains($0.id) }.map(Item.app) + [.add]
        case .system(let system):
            return library.games(in: system).map(Item.game) + [.add]
        }
    }

    /// A system tab shows that console's box scans in their own shape; mixed tabs show portrait art.
    private var tileArt: ArtKind {
        if case .system = tab { return .box }
        return .portrait
    }

    private var tileAspect: CGFloat {
        if case .system(let system) = tab { return tileArt.aspectRatio(for: system) }
        return tileArt.aspectRatio()
    }

    private var focused: Item? {
        items.indices.contains(model.focus) ? items[model.focus] : nil
    }

    var body: some View {
        GeometryReader { geo in
            // A short, wide screen gets the single shelf; taller screens keep the multi-row grid.
            let shelf = geo.size.height < 480 && geo.size.width > geo.size.height
            let columns = shelf ? 1 : max(2, Int((geo.size.width - 40) / 172))
            VStack(spacing: 0) {
                topBar(narrow: geo.size.width < 600)
                tabBar
                if shelf {
                    // Landscape on a phone: one row of covers that scrolls sideways, sized to the space between
                    // the tabs and the info strip, so nothing is cut off or hidden behind the strip.
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 16) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                    tile(item, focused: index == model.focus)
                                        .id(item.id)
                                        .onTapGesture {
                                            if model.focus == index { activate(item) } else { model.focus = index }
                                        }
                                }
                            }
                            .padding(.horizontal, 24)
                            .padding(.top, 14)
                            .padding(.bottom, 10)
                        }
                        .scrollIndicators(.hidden)
                        // The focused cover's glow spills past the row instead of being cut into a rectangle.
                        .scrollClipDisabled()
                        .onChange(of: model.focus) { _, index in
                            guard items.indices.contains(index) else { return }
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(items[index].id, anchor: .center) }
                        }
                    }
                    // The strip drops into the space beside the home indicator, which sits in the middle and
                    // doesn't touch text at either side. That height goes to the covers instead.
                    hintBar(narrow: false, plain: true)
                        .padding(.bottom, -max(geo.safeAreaInsets.bottom - 4, 0))
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columns), spacing: 16
                            ) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                    tile(item, focused: index == model.focus)
                                        .id(item.id)
                                        .onTapGesture {
                                            if model.focus == index { activate(item) } else { model.focus = index }
                                        }
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 18)
                        }
                        .scrollIndicators(.hidden)
                        // Tiles fade out under the tabs instead of being cut by a hard edge.
                        .mask {
                            VStack(spacing: 0) {
                                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 26)
                                Color.black
                            }
                            // Reach under the floating info strip so tiles pass beneath its glass.
                            .ignoresSafeArea(edges: .bottom)
                        }
                        // The info strip floats over the grid; the inset keeps the last row clear of it.
                        .safeAreaInset(edge: .bottom, spacing: 0) { hintBar(narrow: geo.size.width < 600) }
                        .onChange(of: model.focus) { _, index in
                            guard items.indices.contains(index) else { return }
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(items[index].id, anchor: .center) }
                        }
                    }
                }
            }
            .onAppear { model.columns = columns; model.shelf = shelf }
            .onChange(of: columns) { _, value in model.columns = value }
            .onChange(of: shelf) { _, value in model.shelf = value }
        }
        .onAppear { pad.push("grid", handle) }
        .onDisappear { pad.pop("grid") }
    }

    // MARK: Bars

    private func topBar(narrow: Bool) -> some View {
        HStack(spacing: narrow ? 8 : 12) {
            TexelMark().frame(width: 30, height: 30)
            if !narrow { Text("texel").font(Theme.display(22)) }
            Spacer(minLength: 4)
            if pad.isConnected {
                HStack(spacing: 6) {
                    Image(systemName: "gamecontroller.fill")
                    if !narrow { Text(pad.name.isEmpty ? "Controller".localized : pad.name).lineLimit(1) }
                    if let battery = pad.battery { Text("\(Int(battery * 100))%").font(Theme.mono(11)) }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10).frame(height: 30)
                .background(.white.opacity(0.1), in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Controller connected")
            }
            Button { app.showPanel = true } label: {
                StatusCluster()
                    .fixedSize()
                    .padding(.horizontal, 12).frame(height: 36)
                    .glassCard(cornerRadius: 18)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the quick menu")
            Button { app.layoutMode = .touch } label: {
                Image(systemName: "rectangle.grid.1x2")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .glassCard(cornerRadius: 18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Switch to touch layout")
            Button { app.showSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .glassCard(cornerRadius: 18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private var tabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Array(tabs.enumerated()), id: \.offset) { index, item in
                        Button {
                            model.tabIndex = index
                            model.focus = 0
                        } label: {
                            Text(item.title.localized)
                                .font(Theme.mono(13, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(height: 36)
                                .background {
                                    if index == model.tabIndex {
                                        Capsule().fill(Theme.brand)
                                    } else {
                                        Capsule().fill(.white.opacity(0.1))
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .padding(.horizontal, 20)
            }
            .scrollIndicators(.hidden)
            .padding(.top, 14)
            .onChange(of: model.tabIndex) { _, index in
                withAnimation { proxy.scrollTo(index, anchor: .center) }
            }
        }
    }

    private func hintBar(narrow: Bool, plain: Bool = false) -> some View {
        let title = VStack(alignment: .leading, spacing: 1) {
            Text(focusTitle).font(Theme.display(17)).lineLimit(1)
            Text(focusSubtitle.localized).font(Theme.mono(12)).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
        }
        let hints = HStack(spacing: narrow ? 12 : 16) {
            hint("A", "Open")
            hint("Y", "Favorite")
            hint("L1 R1", "Tabs")
            hint("☰", "Menu")
        }
        .fixedSize()
        return Group {
            if narrow {
                VStack(alignment: .leading, spacing: 10) {
                    title
                    if pad.isConnected { hints }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 16) {
                    title
                    Spacer(minLength: 8)
                    if pad.isConnected { hints }
                }
                .frame(height: plain ? 44 : 52)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, plain ? 8 : 18)
        .background {
            // Floating over a grid it needs a glass plate to stay readable. Under the shelf nothing is behind it,
            // so it is plain text on the background.
            if !plain {
                Color.clear.glassCard(cornerRadius: 24)
                    .shadow(color: .black.opacity(0.4), radius: 18, y: 8)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, plain ? 0 : 8)
        .padding(.bottom, 6)
    }

    private func hint(_ glyph: String, _ label: String) -> some View {
        HStack(spacing: 6) {
            Text(glyph)
                .font(Theme.mono(11, weight: .bold))
                .padding(.horizontal, 7).frame(minWidth: 24, minHeight: 24)
                .background(.white.opacity(0.18), in: Capsule())
            Text(label.localized).font(.caption.weight(.semibold))
        }
    }

    private var focusTitle: String {
        switch focused {
        case .game(let game): game.title
        case .app(let app): app.name
        case .add, nil: (tab == .ios ? "Add an iOS game" : "Import games").localized
        }
    }

    private var focusSubtitle: String {
        switch focused {
        case .game(let game): "\(game.system.name) · \(game.sizeText)"
        case .app(let app): "\(app.genre) · \(app.developer)"
        case .add, nil: tab == .ios ? "Search the App Store" : "ZIP, 7z and loose files"
        }
    }

    // MARK: Tiles

    @ViewBuilder
    private func tile(_ item: Item, focused: Bool) -> some View {
        // A gentle corner: a tighter curve was slicing into the artwork at the edges of a cover.
        let radius: CGFloat = 12
        Group {
            switch item {
            case .game(let game):
                GameArtwork(game: game, art: tileArt, isMixedGrid: tab == .all)
                    .task(id: tileArt) {
                        if tab == .all { library.prepareGridArt(for: game, preferring: tileArt) }
                    }
            case .app(let app):
                ZStack {
                    LinearGradient(
                        colors: [.white.opacity(0.16), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom)
                    VStack(spacing: 10) {
                        AppIconView(app: app, size: 84)
                        Text(app.name)
                            .font(Theme.display(14, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2).multilineTextAlignment(.center)
                            .padding(.horizontal, 10)
                    }
                }
            case .add:
                ZStack {
                    Color.white.opacity(0.07)
                    VStack(spacing: 10) {
                        Image(systemName: "plus").font(.system(size: 34, weight: .semibold))
                        Text(tab == .ios ? "Add game" : "Import").font(Theme.display(15, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .aspectRatio(tileAspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .focusRing(focused, cornerRadius: radius)
        .zIndex(focused ? 1 : 0)
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            if case .game(let game) = item { ChangeArtworkButton(game: game, slot: tileArt) }
        }
    }

    // MARK: Input

    private func activate(_ item: Item) {
        switch item {
        case .game(let game): app.selectedGame = game
        case .app(let storeApp): StoreOpener.open(storeApp)
        case .add:
            if tab == .ios { app.showAddApp = true } else { app.showAddGames = true }
        }
    }

    private func handle(_ command: PadCommand) {
        let last = max(items.count - 1, 0)
        switch command {
        case .left: model.focus = max(model.focus - 1, 0)
        case .right: model.focus = min(model.focus + 1, last)
        case .up: if !model.shelf, model.focus - model.columns >= 0 { model.focus -= model.columns }
        case .down: if !model.shelf { model.focus = min(model.focus + model.columns, last) }
        case .confirm: if let focused { activate(focused) }
        case .favorite: if case .game(let game) = focused { library.toggleFavorite(game) }
        case .previousTab: switchTab(by: -1)
        case .nextTab: switchTab(by: 1)
        case .back: if model.tabIndex != 0 { model.tabIndex = 0; model.focus = 0 }
        case .menu, .secondary: break
        }
    }

    private func switchTab(by step: Int) {
        let count = tabs.count
        model.tabIndex = (model.tabIndex + step + count) % count
        model.focus = 0
    }
}
