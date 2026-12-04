import PhotosUI
import SwiftUI

/// Chooses the cover an iOS game shows in grid view, so it can match the console games around it:
/// portrait art from SteamGridDB, one of the game's App Store screenshots, or a picture from Photos.
struct AppArtworkSheet: View {
    let app: StoreApp
    @Environment(LauncherStore.self) private var launcher
    @Environment(ControllerManager.self) private var pad
    @Environment(\.dismiss) private var dismiss
    @State private var searchName: String
    @State private var matchedName: String?
    @State private var catalog: [CoverArt.Option]?
    @State private var screenshots: [CoverArt.Option]?
    @State private var failedThumbnails: Set<URL> = []
    @State private var chosen: URL?
    @State private var applying: URL?
    @State private var loadingPhoto = false
    @State private var showSaveError = false
    @State private var photo: PhotosPickerItem?

    init(app: StoreApp) {
        self.app = app
        _searchName = State(initialValue: AppArtFiles.searchNames(for: app.name).first ?? app.name)
    }

    private var busy: Bool { applying != nil || loadingPhoto }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    Text("Shown on this game’s tile in grid view, like a console game’s cover.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if launcher.cover(for: app) != nil {
                        Button("Use App Store icon", systemImage: "arrow.uturn.backward") {
                            launcher.removeCover(for: app)
                            chosen = nil
                        }
                        .disabled(busy)
                        .accessibilityIdentifier("appArtwork.useIcon")
                    }
                    steamGridSection
                    screenshotSection
                }
                .padding(20)
            }
            .softScrollEdges()
            .navigationTitle("Artwork")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { await searchCatalog(automatic: true) }
        .task { screenshots = await AppArtFiles.storeScreenshots(for: app.id) }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            loadingPhoto = true
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let cover = CoverFiles.normalized(data),
                   launcher.setCover(cover, for: app) {
                    chosen = nil
                } else {
                    showSaveError = true
                }
                photo = nil
                loadingPhoto = false
            }
        }
        .onAppear { pad.push("appArtwork") { if $0 == .back { dismiss() } } }
        .onDisappear { pad.pop("appArtwork") }
        .alert("Couldn’t save artwork", isPresented: $showSaveError) {
            Button("OK") {}
        } message: {
            Text("Try the image again or choose another cover.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Group {
                if let cover = launcher.cover(for: app) {
                    Image(uiImage: cover).resizable().scaledToFit()
                        .frame(width: 60, height: 76)
                        .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel("Current artwork")
                } else {
                    AppIconView(app: app, size: 60)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(Theme.display(19)).lineLimit(2)
                Text("iOS game").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            PhotosPicker(selection: $photo, matching: .images) {
                Image(systemName: "photo.badge.plus")
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.1), in: Circle())
            }
            .accessibilityLabel("Choose from Photos")
            .disabled(busy)
        }
    }

    // MARK: SteamGridDB

    @ViewBuilder
    private var steamGridSection: some View {
        Text("SteamGridDB").font(.headline).accessibilityAddTraits(.isHeader)
        HStack(spacing: 8) {
            TextField("Game name", text: $searchName)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { Task { await searchCatalog(automatic: false) } }
                .accessibilityIdentifier("appArtwork.search")
            Button("Search") { Task { await searchCatalog(automatic: false) } }
                .buttonStyle(.bordered)
                .disabled(searchName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        if let catalog {
            let visible = catalog.filter { !failedThumbnails.contains($0.url) }
            if visible.isEmpty {
                Text("SteamGridDB has no covers under this name. Try another name, a screenshot or Photos.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                if let matchedName, CoverArt.key(matchedName) != CoverArt.key(app.name) {
                    Text(String(format: "Covers for %@".localized, matchedName))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                optionGrid(visible, minimum: 124, height: 172, section: "catalog")
            }
        } else {
            HStack(spacing: 10) { ProgressView(); Text("Looking for artwork…") }
                .foregroundStyle(.secondary)
        }
    }

    /// The first look tries the App Store name, then the name without its subtitle. A search the player typed
    /// uses that name alone.
    private func searchCatalog(automatic: Bool) async {
        catalog = nil
        matchedName = nil
        failedThumbnails.removeAll()
        let names = automatic ? AppArtFiles.searchNames(for: app.name)
            : [searchName.trimmingCharacters(in: .whitespaces)]
        for name in names where !name.isEmpty {
            guard let game = await SteamGridDB.game(for: name, exactOnly: false) else { continue }
            let options = await SteamGridDB.images(.portrait, for: game, offerOtherShapes: true)
            guard !Task.isCancelled else { return }
            if !options.isEmpty || name == names.last {
                matchedName = game.name
                catalog = options
                if automatic { searchName = name }
                return
            }
        }
        catalog = []
    }

    // MARK: Screenshots

    @ViewBuilder
    private var screenshotSection: some View {
        Text("App Store screenshots").font(.headline).accessibilityAddTraits(.isHeader)
        if let screenshots {
            let visible = screenshots.filter { thumb in !failedThumbnails.contains(thumb.thumb ?? thumb.url) }
            if visible.isEmpty {
                Text("No screenshots loaded. Check the connection and open Artwork again.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                optionGrid(visible, minimum: 150, height: 150, section: "screenshot")
            }
        } else {
            HStack(spacing: 10) { ProgressView(); Text("Loading screenshots…") }
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Choices

    private func optionGrid(_ options: [CoverArt.Option], minimum: CGFloat, height: CGFloat, section: String) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 12)], spacing: 16) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                choice(option, index: index, height: height, section: section)
            }
        }
    }

    private func choice(_ option: CoverArt.Option, index: Int, height: CGFloat, section: String) -> some View {
        let selected = chosen == option.url
        let preview = option.thumb ?? option.url
        return Button { apply(option) } label: {
            AsyncImage(url: preview) { phase in
                switch phase {
                case .success(let image): image.resizable().scaledToFit()
                case .failure: Color.clear.onAppear { failedThumbnails.insert(preview) }
                default: ProgressView()
                }
            }
            .id(preview)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette).foregroundStyle(.black, Theme.v)
                        .padding(6)
                }
            }
            .overlay { if applying == option.url { ProgressView().controlSize(.large) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel("\(option.kind.label.localized) \(index + 1), \(option.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("appArtwork.\(section).\(index)")
    }

    private func apply(_ option: CoverArt.Option) {
        applying = option.url
        Task {
            var data = await CoverArt.shared.download(option)
            // Apple's server may refuse the enlarged size; the listed screenshot still makes a cover.
            if data == nil, let thumb = option.thumb, thumb != option.url {
                data = await CoverArt.image(at: thumb)
            }
            if let data, launcher.setCover(data, for: app) {
                chosen = option.url
            } else {
                showSaveError = true
            }
            applying = nil
        }
    }
}
