import SwiftUI
import UniformTypeIdentifiers

private struct GameSaveExport: Identifiable {
    let file: URL
    var id: URL { file }
}

private struct ExportSavePicker: UIViewControllerRepresentable {
    let file: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [file], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

/// Open from the library after play ends so an active core cannot overwrite an imported card.
struct GameSaveFilesView: View {
    let game: Game
    @Environment(\.dismiss) private var dismiss
    @Environment(ProStore.self) private var pro
    @Environment(AppModel.self) private var app
    @State private var states: [SaveSlot] = []
    @State private var cards: [URL] = []
    @State private var battery: URL?
    @State private var incoming: URL?
    @State private var destination: URL?
    @State private var selecting = false
    @State private var confirm = false
    @State private var busy = false
    @State private var message: String?
    @State private var export: GameSaveExport?
    /// This screen is itself a sheet, so the paywall opens from here rather than from the app's root.
    @State private var showPaywall = false

    private var support: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }
    private var batteryFile: URL { SaveStateStore.batterySaveURL(for: game.id) }
    private var hasBattery: Bool { [.gb, .gbc, .gba, .nes, .snes, .n64, .genesis, .nds, .ps1].contains(game.system) }

    var body: some View {
        NavigationStack {
            List {
                Section("Manual save states") {
                    ForEach(states) { slot in
                        Button {
                            Task { await exportState(slot) }
                        } label: {
                            Label("Slot \(slot.index) · \(slot.date.formatted(date: .abbreviated, time: .shortened))", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button {
                        if pro.isPro || states.count < ProStore.freeSaveSlots { choose(nil) } else { showPaywall = true }
                    } label: {
                        HStack {
                            Text("Import into a new slot")
                            if !pro.isPro && states.count >= ProStore.freeSaveSlots {
                                Spacer()
                                ProBadge()
                            }
                        }
                    }
                }
                if game.system == .gamecube { GameCubeSaveSection(game: game, exportFile: presentExport) }
                if game.system == .n3ds { N3DSSaveSection(game: game, exportFile: presentExport) }
                if hasBattery {
                    Section(game.system == .ps1 ? "PlayStation memory card" : "In-game save") {
                        if let battery { Button("Export to Files") { export = GameSaveExport(file: battery) } }
                        Button("Import from Files") { choose(batteryFile) }
                    }
                }
                if game.system == .ps2 || game.system == .dreamcast {
                    Section(game.system == .ps2 ? "PS2 memory cards" : "Dreamcast VMUs") {
                        if cards.isEmpty { Text("Start the game to create its memory cards.").foregroundStyle(.secondary) }
                        ForEach(cards, id: \.self) { card in
                            Menu(card.lastPathComponent) {
                                Button("Export to Files") { export = GameSaveExport(file: card) }
                                Button("Import into this card") { choose(card) }
                            }
                        }
                    }
                }
                if let message { Text(message.localized).font(.footnote) }
                if busy { ProgressView() }
            }
            .disabled(busy)
            .navigationTitle("Save files")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { refresh() }
            .fileImporter(isPresented: $selecting, allowedContentTypes: [.item]) { result in
                do {
                    incoming = try result.get()
                    if let destination, FileManager.default.fileExists(atPath: destination.path) { confirm = true }
                    else { Task { await importFile() } }
                } catch { if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription } }
            }
            .confirmationDialog("Replace this game's saved data?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Replace", role: .destructive) { Task { await importFile() } }
                Button("Cancel", role: .cancel) { incoming = nil }
            }
            .sheet(item: $export, onDismiss: clearExport) { item in Group { ExportSavePicker(file: item.file) }.texelEnvironment() }
            .sheet(isPresented: $showPaywall) { Group { PaywallView(highlight: .saveStates) }.texelEnvironment() }
            .onDisappear { if export == nil { clearExport() } }
        }
    }

    private func choose(_ file: URL?) { destination = file; incoming = nil; selecting = true }

    private func refresh() {
        states = SaveStateStore.slots(for: game.id)
        let fm = FileManager.default
        battery = fm.fileExists(atPath: batteryFile.path) ? batteryFile : nil
        let root = game.system == .ps2 ? GameMemoryCards.ps2Directory(for: game.id, support: support)
            : support.appendingPathComponent("MemoryCards/Dreamcast/" + game.id.uuidString)
        cards = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { ["ps2", "mcd", "bin"].contains($0.pathExtension.lowercased()) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    @State private var exportFolder: URL?
    private func clearExport() {
        if let exportFolder { try? FileManager.default.removeItem(at: exportFolder); self.exportFolder = nil }
    }

    private func presentExport(_ file: URL, _ folder: URL) {
        clearExport()
        exportFolder = folder
        export = GameSaveExport(file: file)
    }

    private func exportState(_ slot: SaveSlot) async {
        busy = true
        defer { busy = false }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            let file = try await Task.detached(priority: .userInitiated) {
                guard let bytes = SaveStateStore.read(slot), !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let file = folder.appendingPathComponent(slot.id + ".state")
                try bytes.write(to: file, options: .atomic)
                return file
            }.value
            presentExport(file, folder)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            message = error.localizedDescription
        }
    }

    private func importFile() async {
        guard let source = incoming else { return }
        incoming = nil
        let target = destination
        let system = game.system
        let gameID = game.id
        busy = true
        defer { busy = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                let accessed = source.startAccessingSecurityScopedResource()
                defer { if accessed { source.stopAccessingSecurityScopedResource() } }
                try NSFileCoordinator().coordinateReading(source) { url in
                    let fm = FileManager.default
                    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard info.isRegularFile == true, let count = info.fileSize, count > 0 else { throw CocoaError(.fileReadCorruptFile) }
                    if let target {
                        let old = try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize
                        guard count <= 128 << 20, old == nil || count == old, system != .ps1 || count == 128 << 10 else { throw CocoaError(.fileReadCorruptFile) }
                        try Data(contentsOf: url, options: .mappedIfSafe).write(to: target, options: .atomic)
                    } else {
                        guard url.pathExtension.lowercased() == "state", count <= 1024 << 20 else { throw CocoaError(.fileReadCorruptFile) }
                        let dir = SaveStateStore.directory(for: gameID)
                        let next = (SaveStateStore.slots(for: gameID).map(\.index).max() ?? 0) + 1
                        let temp = dir.appendingPathComponent(UUID().uuidString)
                        defer { try? fm.removeItem(at: temp) }
                        try fm.copyItem(at: url, to: temp)
                        try fm.moveItem(at: temp, to: dir.appendingPathComponent("manual-\(next).state"))
                    }
                }
            }.value
            message = "Save imported."
            refresh()
        } catch { message = error.localizedDescription }
    }
}

private struct GameCubeSaveSection: View {
    let game: Game
    let exportFile: (URL, URL) -> Void
    @Environment(LibraryStore.self) private var library
    @State private var store: GameCubeSaveFiles?
    @State private var entries: [GameCubeSaveFiles.Entry] = []
    @State private var region = GameCubeSaveFiles.Region.usa
    @State private var slot = GameCubeSaveFiles.Slot.a
    @State private var selecting = false
    @State private var pending: GameCubeSaveFiles.Import?
    @State private var confirm = false
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Section("GameCube memory card") {
            if let store {
                ForEach(entries) { entry in
                    Button {
                        Task { await exportSave(entry, from: store) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(entry.name)
                                Text(entry.location.label.localized).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "square.and.arrow.up")
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Export \(entry.name), \(entry.location.label)")
                }
                if entries.isEmpty { Text("No memory card saves for this game yet.").foregroundStyle(.secondary) }
                if store.title.region == nil {
                    Picker("Card region", selection: $region) {
                        ForEach(GameCubeSaveFiles.Region.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                Picker("Import destination", selection: $slot) {
                    ForEach(GameCubeSaveFiles.Slot.allCases, id: \.self) { Text($0.rawValue.localized).tag($0) }
                }
                .pickerStyle(.segmented)
                Button {
                    pending = nil
                    selecting = true
                } label: {
                    Text("Import .gci from Files")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
            if busy { ProgressView() }
            if let message { Text(message.localized).font(.footnote) }
        }
        .disabled(busy)
        .task {
            let disc = library.fileURL(for: game)
            let support = URL.applicationSupportDirectory
            guard let match = await Task.detached(priority: .userInitiated, operation: {
                GameCubeSaveFiles(disc: disc, support: support)
            }).value else {
                message = "The GameCube title ID could not be read from this disc."
                return
            }
            store = match
            await reload(match)
            let found = Set(entries.map { $0.location.region })
            region = match.title.region ?? (found.count == 1 ? found.first : nil) ?? match.suggestedRegion
        }
        .fileImporter(isPresented: $selecting, allowedContentTypes: [UTType(filenameExtension: "gci") ?? .data]) { result in
            do {
                let url = try result.get()
                if let store { Task { await prepare(url, for: store) } }
            } catch { if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription } }
        }
        .confirmationDialog("Replace this GameCube save?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Replace saved data", role: .destructive) {
                if let pending, let store { Task { await install(pending, in: store, replacing: true) } }
                pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        }
    }

    private func reload(_ store: GameCubeSaveFiles) async {
        do { entries = try await Task.detached(priority: .userInitiated) { try store.entries() }.value }
        catch { message = error.localizedDescription }
    }

    private func prepare(_ url: URL, for store: GameCubeSaveFiles) async {
        let location = GameCubeSaveFiles.Location(region: region, slot: slot)
        busy = true
        defer { busy = false }
        do {
            let item = try await Task.detached(priority: .userInitiated) {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                var staged: GameCubeSaveFiles.Import?
                try NSFileCoordinator().coordinateReading(url) { staged = try store.prepare($0, into: location) }
                guard let staged else { throw CocoaError(.fileReadCorruptFile) }
                return staged
            }.value
            if item.replacesSave { pending = item; confirm = true }
            else { await install(item, in: store, replacing: false) }
        } catch { message = error.localizedDescription }
    }

    private func install(_ item: GameCubeSaveFiles.Import, in store: GameCubeSaveFiles, replacing: Bool) async {
        busy = true
        defer { busy = false }
        do {
            try await Task.detached(priority: .userInitiated) { try store.install(item, replacing: replacing) }.value
            message = "GameCube save imported."
            await reload(store)
        } catch { message = error.localizedDescription }
    }

    private func exportSave(_ entry: GameCubeSaveFiles.Entry, from store: GameCubeSaveFiles) async {
        busy = true
        defer { busy = false }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            let file = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                return try store.export(entry, into: folder)
            }.value
            exportFile(file, folder)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            message = error.localizedDescription
        }
    }

}

private extension NSFileCoordinator {
    func coordinateReading(_ url: URL, operation: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var operationError: Error?
        coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { coordinated in
            do { try operation(coordinated) } catch { operationError = error }
        }
        if let error = coordinationError ?? operationError as NSError? { throw error }
    }
}

/// A 3DS game's own save (the save archive in the 3DS core's virtual SD card), exported and imported as a folder of
/// save files: the layout Checkpoint and JKSM use on a 3DS, so saves move between Texel, a 3DS and other emulators.
/// Also says whether an update is installed for the game.
/// The sheet behind a Switch game's "Updates and DLC" button.
struct SwitchAddOnsView: View {
    let game: Game
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List { SwitchAddOnsSection(game: game) }
                .navigationTitle("Updates and DLC")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// A Switch game's installed update and DLC. Both are added like games, from Add games.
private struct SwitchAddOnsSection: View {
    let game: Game
    @Environment(LibraryStore.self) private var library
    @State private var titleID: UInt64?
    @State private var update: SwitchPackage.InstalledUpdate?
    @State private var addOns = 0
    // One dialog per button: a dialog on the Section itself is attached to every row and never shows.
    @State private var confirmUpdate = false
    @State private var confirmAddOns = false

    var body: some View {
        Section {
            if let base = titleID {
                if let update {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Update installed", systemImage: "checkmark.circle")
                        if let name = update.name { Text(verbatim: name).font(.caption).foregroundStyle(.secondary) }
                    }
                    Button("Remove update", role: .destructive) { confirmUpdate = true }
                        .confirmationDialog("Remove this game's update?", isPresented: $confirmUpdate, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) { SwitchPackage.removeUpdate(forGame: base); refresh() }
                            Button("Cancel", role: .cancel) {}
                        } message: { Text("The file is deleted from Texel. Your saves stay. You can add it again later.") }
                } else {
                    Text("No update installed.").foregroundStyle(.secondary)
                }
                if addOns > 0 {
                    Label(String(format: "DLC installed: %lld".localized, addOns), systemImage: "checkmark.circle")
                    Button("Remove DLC", role: .destructive) { confirmAddOns = true }
                        .confirmationDialog("Remove this game's DLC?", isPresented: $confirmAddOns, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) { SwitchPackage.removeAddOns(forGame: base); refresh() }
                            Button("Cancel", role: .cancel) {}
                        } message: { Text("The file is deleted from Texel. Your saves stay. You can add it again later.") }
                } else {
                    Text("No DLC installed.").foregroundStyle(.secondary)
                }
            } else {
                Text("Texel couldn’t read this game’s title ID.").foregroundStyle(.secondary)
            }
        } footer: {
            Text("Add an update or DLC (.nsp) the same way you add a game. Texel installs it for this game.")
        }
        .task { refresh() }
    }

    private func refresh() {
        let base = SwitchPackage.titleID(of: library.fileURL(for: game)).map { $0 & ~0x1FFF }
        titleID = base
        update = base.flatMap { SwitchPackage.installedUpdate(forGame: $0) }
        addOns = base.map { SwitchPackage.installedAddOns(forGame: $0).count } ?? 0
    }
}

private struct N3DSSaveSection: View {
    let game: Game
    let exportFile: (URL, URL) -> Void
    @Environment(LibraryStore.self) private var library
    @State private var titleID: UInt64?
    @State private var hasSave = false
    @State private var hasUpdate = false
    @State private var hasExtData = false
    @State private var importingExtData = false
    @State private var selecting = false
    @State private var incoming: URL?
    @State private var confirm = false
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Section {
            if let titleID {
                if hasSave {
                    Button("Export to Files") { export(titleID) }
                } else {
                    Text("No save yet. Play the game and save in it first.").foregroundStyle(.secondary)
                }
                Button("Import from Files") { importingExtData = false; selecting = true }
                if hasExtData {
                    Button("Export extra data") { exportExtData(titleID) }
                    Button("Import extra data") { importingExtData = true; selecting = true }
                }
                if hasUpdate {
                    Label("Update installed", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
            } else {
                Text("Texel couldn’t read this game’s title ID.").foregroundStyle(.secondary)
            }
            if busy { ProgressView() }
            if let message { Text(message.localized).font(.footnote) }
        } header: {
            Text("Nintendo 3DS save")
        } footer: {
            Text("A folder of save files, as Checkpoint and JKSM make on a 3DS. Some games also keep extra data (shared progress, downloads), which moves the same way. Add an update or DLC (.cia) the same way you add a game.")
        }
        .disabled(busy)
        .task { refresh() }
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.folder, .item]) { result in
            do {
                incoming = try result.get()
                if hasSave || importingExtData { confirm = true } else { Task { await importSave() } }
            } catch { if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription } }
        }
        .confirmationDialog("Replace this game's saved data?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Replace", role: .destructive) { Task { await importSave() } }
            Button("Cancel", role: .cancel) { incoming = nil }
        }
    }

    private func refresh() {
        let id = titleID ?? N3DSPackage.titleID(of: library.fileURL(for: game))
        titleID = id
        hasSave = id.map { N3DSPackage.hasSave(forGame: $0) } ?? false
        hasUpdate = id.flatMap { N3DSPackage.installedUpdate(forGame: $0) } != nil
        hasExtData = id.flatMap { N3DSPackage.extDataFolder(forGame: $0, gameFile: library.fileURL(for: game)) } != nil
    }

    private func exportExtData(_ id: UInt64) {
        do {
            let folder = try N3DSPackage.exportExtData(forGame: id, gameFile: library.fileURL(for: game), named: game.title)
            exportFile(folder, folder.deletingLastPathComponent())
        } catch { message = error.localizedDescription }
    }

    private func export(_ id: UInt64) {
        do {
            let folder = try N3DSPackage.exportSave(forGame: id, named: game.title)
            exportFile(folder, folder.deletingLastPathComponent())
        } catch { message = error.localizedDescription }
    }

    private func importSave() async {
        guard let source = incoming, let titleID else { return }
        incoming = nil
        let extData = importingExtData
        let gameFile = library.fileURL(for: game)
        busy = true
        defer { busy = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                let accessed = source.startAccessingSecurityScopedResource()
                defer { if accessed { source.stopAccessingSecurityScopedResource() } }
                try NSFileCoordinator().coordinateReading(source) { url in
                    if extData {
                        try N3DSPackage.importExtData(from: url, forGame: titleID, gameFile: gameFile)
                    } else {
                        try N3DSPackage.importSave(from: url, forGame: titleID)
                    }
                }
            }.value
            message = extData ? "Extra data imported." : "Save imported."
            refresh()
        } catch { message = error.localizedDescription }
    }
}
