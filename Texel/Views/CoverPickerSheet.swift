import PhotosUI
import SwiftUI

struct ArtworkSelection: Identifiable {
    let id: Game.ID
    let slot: ArtKind
}

struct ChangeArtworkButton: View {
    let game: Game
    let slot: ArtKind
    @Environment(AppModel.self) private var app

    var body: some View {
        Button("Change artwork", systemImage: "photo.on.rectangle") {
            app.artworkSelection = ArtworkSelection(id: game.id, slot: slot)
        }
    }
}

/// A game's artwork slots can be chosen independently from the catalog or Photos.
struct CoverPickerSheet: View {
    let game: Game
    @Environment(LibraryStore.self) private var library
    @Environment(ControllerManager.self) private var pad
    @Environment(\.dismiss) private var dismiss
    @State private var slot: ArtKind
    @State private var choices: [ArtKind: [CoverArt.Option]] = [:]
    @State private var failedThumbnails: Set<URL> = []
    @State private var selectedSources: [ArtKind: URL] = [:]
    @State private var applying: URL?
    @State private var loadingPhoto = false
    @State private var showSaveError = false
    @State private var photo: PhotosPickerItem?

    init(game: Game, initialSlot: ArtKind = .wide) {
        self.game = game
        _slot = State(initialValue: initialSlot)
    }

    private var currentImage: UIImage? {
        guard let current = library.games.first(where: { $0.id == game.id }) else { return nil }
        if slot == .wide || slot == .portrait {
            return CoverFiles.image(for: current, preferring: slot, fitting: slot.aspectRatio())
        }
        return CoverFiles.image(for: current, exactly: slot)
    }

    private var slotNote: String {
        switch slot {
        case .wide: "Used for the featured game and wide library tiles."
        case .portrait: "Used for the other quick-play covers and portrait library tiles."
        case .box: "Shown when one console is selected."
        case .hero: "A panoramic background used when a game has no cover."
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        if let currentImage {
                            Image(uiImage: currentImage).resizable().scaledToFit()
                                .frame(width: 76, height: 60)
                                .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 6))
                                .accessibilityLabel("Current \(slot.label.localized.lowercased()) artwork")
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(game.title).font(Theme.display(19)).lineLimit(2)
                            Text(game.system.name).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 2)
                        PhotosPicker(selection: $photo, matching: .images) {
                            Image(systemName: "photo.badge.plus")
                                .frame(width: 44, height: 44)
                                .background(.white.opacity(0.1), in: Circle())
                        }
                        .accessibilityLabel("Choose from Photos")
                        .disabled(applying != nil || loadingPhoto)
                    }
                    Picker("Artwork shape", selection: $slot) {
                        ForEach(ArtKind.allCases) { Text($0.label.localized).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(slotNote.localized).font(.footnote).foregroundStyle(.secondary)
                    catalog
                }
                .padding(20)
            }
            .softScrollEdges()
            .navigationTitle("Artwork")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task(id: slot) { await load(slot) }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            let destination = slot
            loadingPhoto = true
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let cover = CoverFiles.normalized(data),
                   library.setArt(cover, kind: destination, for: game.id) {
                    selectedSources[destination] = nil
                } else {
                    showSaveError = true
                }
                photo = nil
                loadingPhoto = false
            }
        }
        .onAppear { pad.push("artwork") { if $0 == .back { dismiss() } } }
        .onDisappear { pad.pop("artwork") }
        .alert("Couldn’t save artwork", isPresented: $showSaveError) {
            Button("OK") {}
        } message: {
            Text("Try the image again or choose another cover.")
        }
    }

    @ViewBuilder
    private var catalog: some View {
        Text(slot == .box ? "Box art database" : "SteamGridDB")
            .font(.headline).accessibilityAddTraits(.isHeader)
        if let options = choices[slot] {
            let visible = options.filter { !failedThumbnails.contains($0.url) }
            if visible.isEmpty {
                Text("No choices loaded for this artwork. Try again or choose from Photos.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Try again") {
                    let requested = slot
                    choices[requested] = nil
                    failedThumbnails.removeAll()
                    Task { await load(requested) }
                }
            } else {
                if (slot == .wide && !visible.contains { $0.kind == .wide })
                    || (slot == .portrait && !visible.contains { $0.kind == .portrait }) {
                    Text("These covers come in other proportions. Texel will fit the whole image into this tile.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                let minimum: CGFloat = slot == .portrait || slot == .box ? 124 : 190
                LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 12)], spacing: 16) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, option in
                        choice(option, index: index)
                    }
                }
            }
        } else {
            HStack(spacing: 10) { ProgressView(); Text("Looking for artwork…") }
                .foregroundStyle(.secondary)
        }
    }

    private func choice(_ option: CoverArt.Option, index: Int) -> some View {
        let selected = selectedSources[slot] == option.url
        let preview = option.thumb.flatMap { failedThumbnails.contains($0) ? nil : $0 } ?? option.url
        return Button { apply(option, to: slot) } label: {
            VStack(alignment: .leading, spacing: 5) {
                AsyncImage(url: preview) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFit()
                    case .failure: Color.clear.onAppear { failedThumbnails.insert(preview) }
                    default: ProgressView()
                    }
                }
                .id(preview)
                .frame(maxWidth: .infinity)
                .frame(height: slot == .portrait || slot == .box ? 172 : 112)
                .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette).foregroundStyle(.black, Theme.v)
                            .padding(6)
                    }
                }
                .overlay { if applying == option.url { ProgressView().controlSize(.large) } }
                Text(option.kind.label.localized).font(.caption.weight(.semibold))
                if !option.region.isEmpty {
                    Text(option.region).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if CoverArt.key(option.name) != CoverArt.key(game.title) {
                    Text(option.name).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(applying != nil || loadingPhoto)
        .accessibilityLabel("\(option.kind.label.localized) \(index + 1), \(option.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("artworkOption.\(slot.rawValue).\(index)")
    }

    private func load(_ requested: ArtKind) async {
        guard choices[requested] == nil else { return }
        let options = await CoverArt.shared.options(for: requested, originalName: game.originalName ?? game.title,
                                                    title: game.title, system: game.system)
        guard !Task.isCancelled else { return }
        choices[requested] = options
    }

    private func apply(_ option: CoverArt.Option, to destination: ArtKind) {
        applying = option.url
        Task {
            if let data = await CoverArt.shared.download(option), library.setArt(data, kind: destination, for: game.id) {
                selectedSources[destination] = option.url
            } else {
                showSaveError = true
            }
            applying = nil
        }
    }
}
