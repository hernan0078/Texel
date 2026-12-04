import MediaPlayer
import SwiftUI

private struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView()
        view.showsRouteButton = false
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

/// Keeps the game's identity, Resume and the music player together while its actions scroll.
struct GamePauseCard<Actions: View>: View {
    let title: String
    var game: Game? = nil
    var availableSize: CGSize? = nil
    var mixesGameAudio = true
    var musicFocus: MusicTransportControls.Focus? = nil
    var musicProviders: Binding<Bool>? = nil
    var soundPresented: Binding<Bool>? = nil
    var brightnessFocused = false
    var shoulderBrightness = false
    var soundFocused = false
    var focusedAction: Int? = nil
    @ViewBuilder let actions: () -> Actions
    @Environment(SystemControls.self) private var controls
    @Environment(ControllerManager.self) private var pad
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var localSound = false

    private enum GameControl { case header, music, brightness }

    private var focusedGameControl: GameControl? {
        if brightnessFocused || soundFocused { return .brightness }
        if musicFocus != nil { return .music }
        return focusedAction == nil ? .header : nil
    }

    private var sound: Binding<Bool> { soundPresented ?? $localSound }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 585 && !typeSize.isAccessibilitySize
            let card = RoundedRectangle(cornerRadius: 24, style: .continuous)
            Group(subviews: actions()) { parts in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        TexelMark().frame(width: 22, height: 22).accessibilityHidden(true)
                        Text("Paused").font(Theme.display(16, weight: .semibold))
                        Spacer(minLength: 4)
                        if let charge = pad.battery, pad.isConnected, charge >= 0 {
                            Label("\(Int(charge * 100))%", systemImage: "gamecontroller.fill").font(Theme.mono(11))
                        }
                        StatusCluster()
                    }
                    Rectangle().fill(.white.opacity(0.09)).frame(height: 1)
                    if wide {
                        HStack(alignment: .top, spacing: 18) {
                            ScrollViewReader { scroll in
                                ScrollView { gameColumn(parts.first) }
                                    .scrollBounceBehavior(.basedOnSize).scrollIndicators(.hidden)
                                    .onChange(of: focusedGameControl) { _, target in
                                        if let target { scroll.scrollTo(target) }
                                    }
                            }
                            .frame(width: min(302, geometry.size.width * 0.44))
                            Rectangle().fill(.white.opacity(0.08)).frame(width: 1)
                            actionList(parts, includesGame: false)
                        }
                    } else {
                        actionList(parts, includesGame: true)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .foregroundStyle(Theme.wafer)
                .background {
                    card.fill(Theme.graphite)
                    card.fill(LinearGradient(colors: [Theme.violet.opacity(0.18), Theme.substrate, Theme.u.opacity(0.09)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .overlay { card.strokeBorder(.white.opacity(0.16), lineWidth: 1).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.45), radius: 15, y: 5)
            }
        }
        .frame(maxWidth: min(724, availableSize?.width ?? 724))
        .frame(height: min(availableSize?.height ?? (verticalSizeClass == .compact ? 316 : 560),
                           (availableSize?.width ?? 724) >= 585 && verticalSizeClass == .compact ? 354 : 600))
        .onAppear { controls.refreshBrightness() }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)) { _ in
            controls.refreshBrightness()
        }
        .sheet(isPresented: sound) { Group { PauseSoundSheet(mixesGameAudio: mixesGameAudio) }.texelEnvironment() }
    }

    private func gameColumn(_ resume: Subview?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if let game {
                    GameArtwork(game: game, showsTitle: false, art: .box, isMixedGrid: true)
                        .frame(width: 50, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if let game {
                        Text(game.system.name).font(Theme.mono(12, weight: .bold)).foregroundStyle(Theme.v)
                    }
                    Text(title).font(.system(.title3, design: .rounded, weight: .bold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .id(GameControl.header)
            resume
            MusicTransportControls(controllerFocus: musicFocus, providersPresented: musicProviders)
                .id(GameControl.music)
            HStack(spacing: 6) {
                brightnessControl
                Button { sound.wrappedValue = true } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.v)
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(soundFocused ? Theme.v : .clear, lineWidth: 2) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Sound settings")
            }
            .id(GameControl.brightness)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var brightnessControl: some View {
        @Bindable var controls = controls
        return VStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "sun.max.fill").foregroundStyle(Theme.v)
                Text("Brightness").font(.caption.weight(.semibold))
                Spacer(minLength: 2)
                if shoulderBrightness, let buttons = pad.shoulderSymbols {
                    HStack(spacing: 2) {
                        Image(systemName: buttons.left)
                        Text("−")
                        Text("+").padding(.leading, 2)
                        Image(systemName: buttons.right)
                    }
                    .foregroundStyle(.secondary)
                    .fixedSize()
                }
                if brightnessFocused {
                    Image(systemName: "arrow.left.and.right").foregroundStyle(Theme.v).accessibilityHidden(true)
                }
                Text(controls.brightness.formatted(.percent.precision(.fractionLength(0))))
                    .font(Theme.mono(11)).foregroundStyle(.secondary)
            }
            .font(.system(size: 11))
            .accessibilityHidden(true)
            Slider(value: $controls.brightness)
                .tint(Theme.v)
                .accessibilityLabel("Display brightness")
                .accessibilityHint(shoulderBrightness && pad.shoulderSymbols != nil
                                   ? "The left shoulder button dims the screen. The right one brightens it." : "")
                .accessibilityValue(controls.brightness.formatted(.percent.precision(.fractionLength(0))))
                .accessibilityIdentifier("pause.brightness")
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(brightnessFocused ? Theme.v : .clear, lineWidth: 2) }
    }

    private func actionList(_ parts: SubviewsCollection, includesGame: Bool) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if includesGame { gameColumn(parts.first).padding(.bottom, 6) }
                    Text("Game controls").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    if includesGame {
                        ForEach(parts.dropFirst()) { action in action }
                    } else {
                        // Side by side there is room for small tiles: three to a row, so most actions show at once.
                        PauseTileGrid(columns: 3, spacing: 6) {
                            ForEach(parts.dropFirst()) { action in action }
                        }
                        .environment(\.pauseTiles, true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .thinScrollIndicator()
            .onChange(of: focusedAction) { _, item in
                if let item { withAnimation(.easeOut(duration: 0.15)) { scroll.scrollTo(item) } }
            }
            .onChange(of: focusedGameControl) { _, target in
                if includesGame, let target { scroll.scrollTo(target) }
            }
        }
    }
}

struct PauseActionLabel: View {
    let title: String
    let icon: String
    var value: String?
    var primary: Bool
    var focused: Bool
    var destructive: Bool

    init(_ title: String, _ icon: String, value: String? = nil, primary: Bool = false, focused: Bool = false, destructive: Bool = false) {
        self.title = title
        self.icon = icon
        self.value = value
        self.primary = primary
        self.focused = focused
        self.destructive = destructive
    }

    @Environment(\.pauseTiles) private var tiles

    var body: some View {
        if tiles { tile } else { row }
    }

    /// Icon over a short name, for the landscape grid and the top row of key actions.
    private var tile: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(primary ? Color.white : destructive ? Theme.rose : Theme.v)
                .frame(height: 18)
            Text(title.localized)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            if let value {
                Text(value.localized).font(Theme.mono(9.5, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 54, maxHeight: .infinity)
        .foregroundStyle(.white)
        .background {
            if primary { shape.fill(LinearGradient(colors: [Theme.violet.opacity(0.86), Theme.u.opacity(0.85)], startPoint: .leading, endPoint: .trailing)) }
            else if destructive { shape.fill(Theme.rose.opacity(focused ? 0.22 : 0.12)) }
            else { shape.fill(.white.opacity(focused ? 0.12 : 0.045)) }
        }
        .overlay { shape.strokeBorder(focused ? Theme.v : .white.opacity(primary ? 0.22 : 0.075), lineWidth: focused ? 2 : 1) }
        .contentShape(shape)
    }

    private var row: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(primary ? Color.white : destructive ? Theme.rose : Theme.v)
                .frame(width: 18)
            Text(title.localized).font(.system(.subheadline, design: .rounded, weight: .semibold))
            if !primary { Spacer(minLength: 0) }
            if let value { Text(value.localized).font(Theme.mono(11, weight: .semibold)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 44)
        .foregroundStyle(.white)
        .background {
            if primary { shape.fill(LinearGradient(colors: [Theme.violet.opacity(0.86), Theme.u.opacity(0.85)], startPoint: .leading, endPoint: .trailing)) }
            else { shape.fill(.white.opacity(focused ? 0.12 : 0.045)) }
        }
        .overlay { shape.strokeBorder(focused ? Theme.v : .white.opacity(primary ? 0.22 : 0.075), lineWidth: focused ? 2 : 1) }
        .contentShape(shape)
    }
}

extension EnvironmentValues {
    /// Pause actions draw as small tiles (icon over name) instead of full-width rows.
    @Entry var pauseTiles = false
}

/// How many grid columns a pause action takes. Anything not marked (notes, pickers) takes a whole row.
private struct PauseTileSpan: LayoutValueKey {
    static let defaultValue = 0
}

extension View {
    /// Marks a pause action as a grid tile, `columns` wide.
    func pauseTile(_ columns: Int = 1) -> some View { layoutValue(key: PauseTileSpan.self, value: columns) }

}

/// A switch in the pause menu: a switch row, or in the tile grid a tile that shows On or Off.
/// Always a Button: the card splits its actions apart before laying them out, and a Button's label is only built in
/// place, where it can see whether it is in the tile grid.
struct PauseToggle: View {
    let title: String
    let symbol: String
    @Binding var isOn: Bool
    var focused = false

    var body: some View {
        Button { isOn.toggle() } label: {
            PauseToggleLabel(title: title, symbol: symbol, isOn: isOn, focused: focused)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title.localized)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

/// A small symbol-only switch for the pause menu (translate, ambient glow, fast forward). Lit when on; the name is
/// read by VoiceOver.
struct PauseIconButton: View {
    let title: String
    let symbol: String
    let isOn: Bool
    var value: String? = nil
    var focused = false
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                if let value { Text(value.localized).font(Theme.mono(11, weight: .bold)) }
            }
            .foregroundStyle(isOn ? Theme.v : .white.opacity(0.7))
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(shape.fill(isOn ? Theme.v.opacity(0.16) : .white.opacity(focused ? 0.12 : 0.045)))
            .overlay { shape.strokeBorder(focused ? Theme.v : .white.opacity(isOn ? 0.25 : 0.075), lineWidth: focused ? 2 : 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title.localized)
        .accessibilityValue((value ?? (isOn ? "On" : "Off")).localized)
    }
}

private struct PauseToggleLabel: View {
    let title: String
    let symbol: String
    let isOn: Bool
    let focused: Bool
    @Environment(\.pauseTiles) private var tiles

    var body: some View {
        if tiles {
            PauseToggleTile(symbol: symbol, isOn: isOn, focused: focused, label: Text(title.localized))
        } else {
            HStack {
                Text(title.localized)
                Spacer(minLength: 8)
                Toggle(title.localized, isOn: .constant(isOn)).labelsHidden().allowsHitTesting(false)
            }
            .padding(.horizontal, 10).frame(minHeight: 44)
            .contentShape(Rectangle())
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(focused ? Theme.v : .clear, lineWidth: 2).allowsHitTesting(false)
            }
        }
    }
}

private struct PauseToggleTile<Label: View>: View {
    let symbol: String
    let isOn: Bool
    let focused: Bool
    let label: Label

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        VStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isOn ? Theme.v : .white.opacity(0.5))
                .frame(height: 18)
            label
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            Text(isOn ? "On" : "Off").font(Theme.mono(9.5, weight: .semibold)).foregroundStyle(isOn ? Theme.v : .secondary)
        }
        .padding(.horizontal, 4).padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 54, maxHeight: .infinity)
        .foregroundStyle(.white)
        .background(shape.fill(isOn ? Theme.v.opacity(0.14) : .white.opacity(focused ? 0.12 : 0.045)))
        .overlay { shape.strokeBorder(focused ? Theme.v : .white.opacity(isOn ? 0.25 : 0.075), lineWidth: focused ? 2 : 1) }
        .contentShape(shape)
    }
}

/// Lays pause actions out in rows of equal tiles; an item without a tile span gets a row of its own.
struct PauseTileGrid: Layout {
    let columns: Int
    var spacing: CGFloat = 6

    private struct Placed { let index: Int; let frame: CGRect }

    private func arrange(width: CGFloat, subviews: Subviews) -> (items: [Placed], height: CGFloat) {
        let tileWidth = max(1, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        var items: [Placed] = []
        var row: [(index: Int, span: Int)] = []
        var used = 0
        var y: CGFloat = 0
        func flush() {
            guard !row.isEmpty else { return }
            var x: CGFloat = 0
            var sized: [(Int, CGSize)] = []
            for (index, span) in row {
                let w = span == 0 ? width : tileWidth * CGFloat(span) + spacing * CGFloat(span - 1)
                let h = subviews[index].sizeThatFits(ProposedViewSize(width: w, height: nil)).height
                sized.append((index, CGSize(width: w, height: h)))
            }
            // Tiles in a row share the tallest one's height, so a two-line name doesn't make a ragged row.
            let rowHeight = sized.map(\.1.height).max() ?? 0
            for (index, size) in sized {
                items.append(Placed(index: index, frame: CGRect(x: x, y: y, width: size.width, height: rowHeight)))
                x += size.width + spacing
            }
            y += rowHeight + spacing
            row = []
            used = 0
        }
        for index in subviews.indices {
            let span = min(subviews[index][PauseTileSpan.self], columns)
            if span == 0 {
                flush()
                row = [(index, 0)]
                flush()
                continue
            }
            if used + span > columns { flush() }
            row.append((index, span))
            used += span
        }
        flush()
        return (items, max(0, y - spacing))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 360
        return CGSize(width: width, height: arrange(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for item in arrange(width: bounds.width, subviews: subviews).items {
            subviews[item.index].place(at: CGPoint(x: bounds.minX + item.frame.minX, y: bounds.minY + item.frame.minY),
                                       proposal: ProposedViewSize(item.frame.size))
        }
    }
}

private struct PauseSoundSheet: View {
    let mixesGameAudio: Bool
    @Environment(SystemControls.self) private var controls
    @Environment(ControllerManager.self) private var pad
    @Environment(\.dismiss) private var dismiss
    @State private var selection = 0

    var body: some View {
        @Bindable var controls = controls
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    level("System volume", selected: selection == 0) { SystemVolumeSlider().frame(height: 32) }
                    if mixesGameAudio {
                        level("Game volume", selected: selection == 1) { Slider(value: $controls.gameLevel).accessibilityLabel("Game volume") }
                    }
                }
                .padding(18)
            }
            .background(Theme.graphite)
            .navigationTitle("Sound settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
        .tint(Theme.v)
        .onAppear { pad.push("pause-sound") { command in
            switch command {
            case .up: selection = max(0, selection - 1)
            case .down: selection = min(mixesGameAudio ? 1 : 0, selection + 1)
            case .left, .right:
                let delta = command == .left ? -0.0625 : 0.0625
                func change(_ value: Double) -> Double { min(1, max(0, value + delta)) }
                if selection == 0 { controls.setVolume(change(controls.volume)) }
                else { controls.gameLevel = change(controls.gameLevel) }
            case .back: dismiss()
            default: break
            }
        } }
        .onDisappear { pad.pop("pause-sound") }
    }

    private func level<Control: View>(_ name: String, selected: Bool, @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(name.localized).font(.subheadline.weight(.semibold)); control() }
            .padding(9)
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected && pad.isConnected ? Theme.v : .clear, lineWidth: 2) }
    }
}


/// The system scroll bar sits inside the list, on top of the menu's buttons. This one is thinner and sits just
/// outside them, in the card's margin; it shows only when the list is longer than its space, and brightens while
/// scrolling.
private struct ThinScrollIndicator: ViewModifier {
    @State private var geometry = ScrollGeometry(contentOffset: .zero, contentSize: .zero, contentInsets: .init(),
                                                 containerSize: .zero)
    @State private var scrolling = false

    func body(content: Content) -> some View {
        content
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: ScrollGeometry.self, of: { $0 }) { _, new in geometry = new }
            .onScrollPhaseChange { _, phase in
                withAnimation(.easeOut(duration: phase.isScrolling ? 0.1 : 0.6)) { scrolling = phase.isScrolling }
            }
            .overlay(alignment: .topTrailing) {
                let visible = geometry.containerSize.height, total = geometry.contentSize.height
                if total > visible + 1, visible > 0 {
                    let length = max(28, visible * visible / total)
                    let travel = visible - length
                    let progress = min(max(geometry.contentOffset.y / (total - visible), 0), 1)
                    Capsule()
                        .fill(.white.opacity(scrolling ? 0.55 : 0.22))
                        .frame(width: 3, height: length)
                        .offset(x: 9, y: travel * progress)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

extension View {
    fileprivate func thinScrollIndicator() -> some View { modifier(ThinScrollIndicator()) }
}
