import AuthenticationServices
import Observation
import UIKit

extension Notification.Name {
    static let texelLibraryContentsChanged = Notification.Name("TexelLibraryContentsChanged")
}

@MainActor @Observable
final class CloudSync {
    private(set) var connection: SyncConnection?
    private(set) var lastSync: Date?
    private(set) var automatic = true
    private(set) var isWorking = false
    private(set) var signingIn = false
    private(set) var status = ""
    private(set) var problem: String?
    private(set) var conflicts: [SyncConflict] = []
    @ObservationIgnored private weak var library: LibraryStore?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var players = Set<UUID>()
    @ObservationIgnored private var active = false
    @ObservationIgnored private var retry = false
    @ObservationIgnored private let signIn = CloudSignIn()

    private struct Settings: Codable {
        var connection: SyncConnection?
        var automatic: Bool
        var lastSync: Date?
    }

    private static var settingsURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("CloudSync/settings.json")
    }

    init() {
        guard FileManager.default.fileExists(atPath: Self.settingsURL.path) else { return }
        do {
            let saved = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: Self.settingsURL))
            connection = saved.connection
            automatic = saved.automatic
            lastSync = saved.lastSync
        } catch { problem = error.localizedDescription }
    }

    private func persist() throws {
        var directory = Self.settingsURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let settings = Settings(connection: connection, automatic: automatic, lastSync: lastSync)
        try JSONEncoder().encode(settings).write(to: Self.settingsURL, options: .atomic)
    }

    func attach(_ library: LibraryStore) { self.library = library; schedule() }
    func foreground(_ value: Bool) {
        active = value
        if value { schedule() } else { scheduled?.cancel(); work?.cancel() }
    }

    func beginPlaying(_ id: UUID) {
        players.insert(id)
        scheduled?.cancel()
        work?.cancel()
    }
    func endPlaying(_ id: UUID) { players.remove(id); schedule() }
    /// Whether a game is open, so nothing else takes over the screen.
    var isPlaying: Bool { !players.isEmpty }
    func libraryChanged() { work?.cancel(); schedule() }

    func setAutomatic(_ value: Bool) {
        automatic = value
        do { try persist() } catch { problem = error.localizedDescription }
        if value { schedule() } else { scheduled?.cancel() }
    }

    private func schedule() {
        scheduled?.cancel()
        guard active, automatic, connection != nil, players.isEmpty else { return }
        scheduled = Task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if work != nil { retry = true } else { syncNow() }
        }
    }

    func chooseFolder(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else { problem = "Files did not grant access to that folder."; return }
        defer { url.stopAccessingSecurityScopedResource() }
        do {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            guard !path.starts(with: URL.documentsDirectory.resolvingSymlinksInPath().pathComponents) else {
                throw SyncProblem("Choose a cloud folder outside Texel’s local game library.")
            }
            let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            try connect(SyncConnection(service: .folder, bookmark: bookmark, folderName: url.lastPathComponent))
        } catch { problem = error.localizedDescription }
    }

    func connectAccount(_ service: SyncService) async {
        guard !signingIn, !isWorking else { return }
        signingIn = true
        defer { signingIn = false }
        do {
            let new = try await signIn.connect(service)
            do { try connect(new) } catch { SyncCredentials.forget(new.id); throw error }
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
        } catch { problem = error.localizedDescription }
    }

    private func connect(_ new: SyncConnection) throws {
        guard connection == nil, work == nil else { throw SyncProblem("Disconnect the current service before choosing another.") }
        connection = new
        lastSync = nil
        do { try persist() } catch { connection = nil; throw error }
        problem = nil
        syncNow()
    }

    func disconnect() {
        guard let old = connection, work == nil else { return }
        scheduled?.cancel()
        let date = lastSync
        connection = nil
        lastSync = nil
        do { try persist() } catch { connection = old; lastSync = date; problem = error.localizedDescription; return }
        SyncCredentials.forget(old.id)
        try? FileManager.default.removeItem(at: Self.settingsURL.deletingLastPathComponent().appendingPathComponent(old.id.uuidString + ".json"))
        try? FileManager.default.removeItem(at: Self.settingsURL.deletingLastPathComponent().appendingPathComponent("Transfers-" + old.id.uuidString))
        conflicts = []
        problem = nil
        status = ""
    }

    func stop() { scheduled?.cancel(); retry = false; work?.cancel() }

    func syncNow(restoreRemoved: Bool = false, choice: SyncChoice? = nil) {
        guard let connection, let library, work == nil, players.isEmpty else { return }
        scheduled?.cancel()
        isWorking = true
        problem = nil
        status = "Checking cloud library"
        let games = library.games, root = library.gamesDirectory, device = UIDevice.current.name
        work = Task {
            defer {
                isWorking = false
                work = nil
                status = ""
                if retry { retry = false; schedule() }
            }
            do {
                conflicts = try await Self.synchronize(connection, store: library, games: games, root: root, device: device,
                                                       restore: restoreRemoved, choice: choice) { self.status = $0 }
                lastSync = Date()
                try persist()
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private nonisolated static func synchronize(_ connection: SyncConnection, store: LibraryStore, games: [Game], root: URL, device: String,
                                                restore: Bool, choice: SyncChoice?,
                                                status: @MainActor (String) -> Void) async throws -> [SyncConflict] {
        try SaveStateStore.finishWritesForSync()
        WiiUSession.finishWritesForSync()
        try Task.checkCancellation()
        let storage: SyncStorage
        if connection.service == .folder {
            guard let bookmark = connection.bookmark else { throw SyncProblem("Reconnect your sync folder in Settings.") }
            storage = try FolderSyncStorage(bookmark: bookmark)
        } else { storage = AccountSyncStorage(connection) }
        let disk = try SyncDisk(support: .applicationSupportDirectory, games: root, writer: connection.id)
        let engine = SyncEngine(storage: storage, disk: disk, writer: connection.id, deviceName: device)
        return try await engine.run(store: store, games: games, restoreRemoved: restore, choice: choice, status: status)
    }
}
