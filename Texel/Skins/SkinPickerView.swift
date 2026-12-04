import SwiftUI
import UniformTypeIdentifiers

/// Choose the on-screen controller for each system: Texel's own skins, or `.deltaskin` files the user imports.
struct SkinPickerView: View {
    @Environment(SkinStore.self) private var skins
    @Environment(ProStore.self) private var pro
    @State private var system: GameSystem = .gba
    @State private var landscapePreview = false
    @State private var showImporter = false
    @State private var showPaywall = false
    @State private var note: String?
    private let preview = GameInput()

    private var systems: [GameSystem] { GameSystem.allCases }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(systems) { item in
                            Button { system = item } label: {
                                Text(item.tag)
                                    .font(Theme.mono(13, weight: .semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 14).frame(height: 34)
                                    .background {
                                        if system == item { Capsule().fill(Theme.brand) } else { Capsule().fill(.white.opacity(0.12)) }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                if LibretroCore.Kind.forSystem(system) == nil {
                    Text(system == .dreamcast ? "Dreamcast support is coming in a Texel update. Its skin is ready for when it arrives."
                         : "\(system.name) games can't be played in this build yet. Its skin is ready for when they can.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Text("Texel skins").font(Theme.display(18))
                Picker("Preview orientation", selection: $landscapePreview) {
                    Label("Portrait", systemImage: "rectangle.portrait").tag(false)
                    Label("Landscape", systemImage: "rectangle").tag(true)
                }
                .pickerStyle(.segmented)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 12)], spacing: 12) {
                    ForEach(PadStyle.choices(for: system)) { style in
                        tile(
                            title: style.name, locked: style.isPro && !pro.isPro,
                            selected: skins.selection(for: system) == "builtin:\(style.id)"
                        ) {
                            ZStack {
                                Color.black
                                if style.usesButtonColors {
                                    ConsoleSkinPreview(system: system, style: style, presentation: landscapePreview ? .landscape : .portrait)
                                        .padding(5)
                                } else {
                                    let width: CGFloat = landscapePreview ? 650 : 350
                                    SkinnedPad(input: preview, style: style, system: system, compact: landscapePreview)
                                        .frame(width: width, height: 340)
                                        .scaleEffect(140 / width)
                                        .frame(width: 140, height: 340 * 140 / width)
                                        .allowsHitTesting(false)
                                }
                            }
                        } action: {
                            if style.isPro && !pro.isPro { showPaywall = true } else { skins.select("builtin:\(style.id)", for: system) }
                        }
                    }
                }

                HStack {
                    Text("Imported skins").font(Theme.display(18))
                    Spacer()
                    Button { showImporter = true } label: { Label("Import", systemImage: "square.and.arrow.down") }
                        .buttonStyle(.bordered)
                }
                if let note { Text(note.localized).font(.footnote).foregroundStyle(.secondary) }
                if skins.skins(for: system).isEmpty {
                    Text("Import a .deltaskin file made for \(system.name). Skins made by the community belong to their authors, so Texel doesn't include any.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 12)], spacing: 12) {
                    ForEach(skins.skins(for: system)) { skin in
                        tile(
                            title: skin.name, locked: false,
                            selected: skins.selection(for: system) == "import:\(skin.id)"
                        ) {
                            ZStack {
                                Color.black
                                if let url = skin.previewURL, let image = DeltaSkin.image(at: url) {
                                    Image(uiImage: image).resizable().scaledToFit()
                                }
                            }
                        } action: {
                            skins.select("import:\(skin.id)", for: system)
                        }
                        .contextMenu {
                            Button(role: .destructive) { skins.delete(skin) } label: { Label("Delete skin", systemImage: "trash") }
                        }
                    }
                }
            }
            .padding(20)
        }
        .softScrollEdges()
        .navigationTitle("Controller skins")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data, .zip], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            var names: [String] = []
            var problems: [String] = []
            for url in urls {
                do { names.append(try skins.importSkin(from: url)) } catch { problems.append(error.localizedDescription) }
            }
            note = (names.isEmpty ? [] : [String(format: "Imported %@.".localized, names.joined(separator: ", "))] + problems).joined(separator: " ")
            if names.isEmpty { note = problems.joined(separator: " ") }
        }
        .sheet(isPresented: $showPaywall) { Group { PaywallView(highlight: .skins) }.texelEnvironment() }
        .onAppear { if !systems.contains(system), let first = systems.first { system = first } }
    }

    private func tile<Preview: View>(
        title: String, locked: Bool, selected: Bool,
        @ViewBuilder preview: () -> Preview, action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                preview()
                    .frame(height: landscapePreview ? 105 : 177)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if locked {
                            Text("PRO").font(Theme.mono(10, weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, 7).frame(height: 20)
                                .background(Theme.brand, in: Capsule())
                                .padding(8)
                        } else if selected {
                            Image(systemName: "checkmark.circle.fill").font(.system(size: 22))
                                .foregroundStyle(Theme.v).padding(8)
                        }
                    }
                Text(title.localized).font(Theme.display(15, weight: .semibold)).lineLimit(1)
            }
            .padding(10)
            .background(.white.opacity(0.07), in: shape)
            .overlay(shape.strokeBorder(Theme.brand, lineWidth: selected ? 2.5 : 0))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
