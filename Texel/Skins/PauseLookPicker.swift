import SwiftUI

/// The pause menu's look block: play inside a console skin, or in full view (the picture fills the screen and the
/// buttons float over it). With a skin, a strip of swatches picks which one. Each change applies at once, so the game
/// behind the dimmed menu shows the result.
struct PauseLookPicker: View {
    enum Focus { case display, skin }

    let system: GameSystem
    var supportsImports = true
    /// Which part a game controller has selected, if any.
    var focus: Focus?
    @Environment(SkinStore.self) private var skins
    @Environment(ProStore.self) private var pro
    @State private var showPaywall = false

    struct Entry: Identifiable {
        let id: String
        let name: String
        let style: PadStyle?
        let isPro: Bool
    }

    /// Every skin the console can wear: the built-in finishes, then the player's imported skins.
    static func entries(for system: GameSystem, skins: SkinStore, supportsImports: Bool) -> [Entry] {
        var list = PadStyle.choices(for: system).map { Entry(id: "builtin:" + $0.id, name: $0.name, style: $0, isPro: $0.isPro) }
        if supportsImports {
            list += skins.skins(for: system).map { Entry(id: "import:" + $0.id, name: $0.name, style: nil, isPro: false) }
        }
        return list
    }

    /// Moves the skin by `step`, skipping finishes the player can't use yet.
    static func step(_ step: Int, system: GameSystem, skins: SkinStore, isPro: Bool, supportsImports: Bool) {
        let usable = entries(for: system, skins: skins, supportsImports: supportsImports).filter { isPro || !$0.isPro }
        guard !usable.isEmpty else { return }
        let current = usable.firstIndex { $0.id == skins.selection(for: system) } ?? 0
        withAnimation(.snappy) { skins.select(usable[(current + step + usable.count) % usable.count].id, for: system) }
    }

    static func setDisplay(_ display: ControllerDisplay, system: GameSystem, skins: SkinStore) {
        withAnimation(.snappy) { skins.setDisplay(display, for: system) }
    }

    var body: some View {
        let display = skins.display(for: system)
        let list = Self.entries(for: system, skins: skins, supportsImports: supportsImports)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                choice(.skin, "Console skin", "rectangle.portrait.bottomhalf.inset.filled", selected: display == .skin)
                choice(.overlay, "Full view", "arrow.up.left.and.arrow.down.right", selected: display == .overlay)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Controller look".localized)
            if display == .skin, list.count > 1 {
                strip(list)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .sheet(isPresented: $showPaywall) { Group { PaywallView(highlight: .skins) }.texelEnvironment() }
    }

    private func choice(_ value: ControllerDisplay, _ title: String, _ symbol: String, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let focused = focus == .display && selected
        return Button { Self.setDisplay(value, system: system, skins: skins) } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                Text(title.localized).font(.system(.subheadline, design: .rounded, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? Theme.v : .white.opacity(0.75))
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(shape.fill(selected ? Theme.v.opacity(0.16) : .white.opacity(0.045)))
            .overlay { shape.strokeBorder(focused ? Theme.v : .white.opacity(selected ? 0.28 : 0.075), lineWidth: focused ? 2 : 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("pause.look.\(value.rawValue)")
    }

    private func strip(_ list: [Entry]) -> some View {
        let selection = skins.selection(for: system)
        return ScrollViewReader { scroll in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(list) { entry in
                        swatch(entry, selected: entry.id == selection).id(entry.id)
                    }
                }
                .padding(.horizontal, 2).padding(.vertical, 3)
            }
            .onAppear { scroll.scrollTo(selection, anchor: .center) }
            // Only a controller's left/right follows the selection; a tapped swatch stays under the finger.
            .onChange(of: selection) { _, id in
                if focus == .skin { withAnimation(.snappy) { scroll.scrollTo(id, anchor: .center) } }
            }
        }
        .accessibilityLabel("Skin".localized)
    }

    private func swatch(_ entry: Entry, selected: Bool) -> some View {
        let locked = entry.isPro && !pro.isPro
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let ring = selected && focus == .skin ? Theme.v : selected ? Theme.v.opacity(0.9) : .white.opacity(0.1)
        return Button {
            if locked { showPaywall = true } else { withAnimation(.snappy) { skins.select(entry.id, for: system) } }
        } label: {
            VStack(spacing: 5) {
                ZStack {
                    shape.fill(shellFill(entry))
                    if let style = entry.style {
                        // A d-pad and two face buttons in the finish's own colours.
                        let faces = style.faceFill.sorted { $0.key < $1.key }.map(\.value)
                        HStack(spacing: 10) {
                            Image(systemName: "plus").font(.system(size: 13, weight: .black)).foregroundStyle(style.dpad)
                            HStack(spacing: 3) {
                                Circle().fill(faces.first ?? style.face).frame(width: 9, height: 9)
                                Circle().fill(faces.dropFirst().first ?? style.face).frame(width: 9, height: 9).offset(y: -4)
                            }
                        }
                    } else {
                        Image(systemName: "photo.artframe").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
                    }
                    if locked {
                        Image(systemName: "lock.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(4).background(.black.opacity(0.55), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(3)
                    }
                }
                .frame(width: 64, height: 40)
                .overlay { shape.strokeBorder(ring, lineWidth: selected ? 2 : 1) }
                Text(entry.name.localized)
                    .font(.system(size: 10.5, weight: selected ? .bold : .medium, design: .rounded))
                    .foregroundStyle(selected ? .white : .white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .lineLimit(2).minimumScaleFactor(0.85)
                    .frame(width: 70, height: 28, alignment: .top)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.name.localized + (locked ? " · Pro" : ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("pause.skin.\(entry.id)")
    }

    private func shellFill(_ entry: Entry) -> AnyShapeStyle {
        guard let style = entry.style else { return AnyShapeStyle(Theme.v.opacity(0.18)) }
        guard let shell = style.shell, !shell.isEmpty else {
            // No shell: the buttons float over the picture.
            return AnyShapeStyle(LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom))
        }
        let colors = shell.count == 1 ? [shell[0], shell[0]] : shell
        return AnyShapeStyle(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
    }
}
