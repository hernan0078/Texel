import Foundation

/// The Vita runtime can read a private installation or a folder selected in Files.
struct VitaSystemFiles {
    struct Installation: Equatable {
        let hasFonts: Bool
        let hasPreinstall: Bool
    }
    enum Status: Equatable { case unlinked, unavailable, linked(Installation), installed(Installation) }
    enum SelectionError: LocalizedError {
        case missingFirmware
        var errorDescription: String? { "Choose an installed firmware folder containing vs0, or a ZIP of that folder. For Vion, choose On My iPhone → Vion → fs." }
    }

    let bookmarkURL: URL
    // A running game may still open modules from a previous installation. Retire old
    // generations on the next app launch, when no session holds them open.
    private static let defaultBookmark: URL = {
        let url = URL.applicationSupportDirectory.appendingPathComponent("System/vita3k/settings/firmware-location")
        VitaSystemFiles(bookmarkURL: url).removeInactiveInstalls()
        return url
    }()
    init() { self.init(bookmarkURL: Self.defaultBookmark) }
    init(bookmarkURL: URL) {
        self.bookmarkURL = bookmarkURL
    }

    private func contents(_ url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)) ?? []
    }

    func inspect(_ selected: URL) throws -> (root: URL, installation: Installation) {
        for root in [selected, selected.appendingPathComponent("fs"), selected.appendingPathComponent("vita_fs")] {
            let modules = contents(root.appendingPathComponent("vs0/sys/external"))
            guard modules.contains(where: {
                $0.pathExtension.lowercased() == "suprx" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }) else { continue }
            let fonts = ["pvf", "pgf"].contains { ext in
                contents(root.appendingPathComponent("sa0/data/font/\(ext)")).contains {
                    $0.pathExtension.lowercased() == ext && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }
            }
            return (root, Installation(hasFonts: fonts, hasPreinstall: !contents(root.appendingPathComponent("pd0")).isEmpty))
        }
        throw SelectionError.missingFirmware
    }

    private static let locationLock = NSLock()

    private struct Selection: Codable {
        var location: Data
        var useForGames: Bool
    }

    private func selection() throws -> Selection {
        let data = try Data(contentsOf: bookmarkURL)
        if let saved = try? PropertyListDecoder().decode(Selection.self, from: data) { return saved }
        // Earlier versions stored the chosen folder bookmark or installation UUID directly.
        return Selection(location: data, useForGames: true)
    }

    var usesPersonalFiles: Bool { (try? selection().useForGames) ?? false }

    var installsDirectory: URL { bookmarkURL.deletingLastPathComponent().appendingPathComponent("Firmware", isDirectory: true) }

    private func installedRoot(_ location: Data) -> URL? {
        guard let text = String(data: location, encoding: .utf8), let id = UUID(uuidString: text) else { return nil }
        return installsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func removeInactiveInstalls() {
        let active: String?
        do { active = installedRoot(try selection().location)?.lastPathComponent }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { active = nil }
        catch { return }
        for folder in contents(installsDirectory) where folder.lastPathComponent != active && UUID(uuidString: folder.lastPathComponent) != nil {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func save(_ selection: Selection) throws {
        var directory = bookmarkURL.deletingLastPathComponent(), attributes = URLResourceValues()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        let data = try PropertyListEncoder().encode(selection)
        try data.write(to: bookmarkURL, options: [.atomic, .completeFileProtection])
    }

    func setUsePersonalFiles(_ enabled: Bool) throws {
        try Self.locationLock.withLock {
            var selected = try selection()
            selected.useForGames = enabled
            try save(selected)
        }
    }

    @discardableResult
    func link(_ selected: URL) throws -> Installation {
        let scoped = selected.startAccessingSecurityScopedResource()
        defer { if scoped { selected.stopAccessingSecurityScopedResource() } }
        let installation = try inspect(selected).installation
        let bookmark = try selected.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        try Self.locationLock.withLock { try save(Selection(location: bookmark, useForGames: true)) }
        return installation
    }

    func selectInstall(_ id: UUID) throws {
        try Self.locationLock.withLock { try save(Selection(location: Data(id.uuidString.utf8), useForGames: true)) }
    }

    final class Access {
        let root: URL
        let installation: Installation
        let isInstalled: Bool
        private let scopedURL: URL?

        fileprivate init(root: URL, installation: Installation, scopedURL: URL?, isInstalled: Bool = false) {
            self.root = root
            self.installation = installation
            self.scopedURL = scopedURL
            self.isInstalled = isInstalled
        }

        deinit { scopedURL?.stopAccessingSecurityScopedResource() }
    }

    /// A new library starts with built-in services. Only open a Files provider when selected for play.
    func accessForPlay() -> Access? {
        guard let selected = try? selection(), selected.useForGames else { return nil }
        return try? access(selected)
    }

    func access() throws -> Access {
        try access(selection())
    }

    /// The emulation thread may open more guest modules after the first frame.
    private func access(_ selectedLocation: Selection) throws -> Access {
        let location = selectedLocation.location
        if let root = installedRoot(location) {
            return Access(root: root, installation: try inspect(root).installation, scopedURL: nil, isInstalled: true)
        }
        var stale = false
        let selected = try URL(resolvingBookmarkData: location, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale)
        let scoped = selected.startAccessingSecurityScopedResource()
        do {
            let resolved = try inspect(selected)
            if stale {
                let refreshed = try selected.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                try Self.locationLock.withLock {
                    if var current = try? selection(), current.location == location {
                        current.location = refreshed
                        try save(current)
                    }
                }
            }
            return Access(root: resolved.root, installation: resolved.installation, scopedURL: scoped ? selected : nil)
        } catch {
            if scoped { selected.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    func status() -> Status {
        guard FileManager.default.fileExists(atPath: bookmarkURL.path) else { return .unlinked }
        guard let access = try? access() else { return .unavailable }
        return access.isInstalled ? .installed(access.installation) : .linked(access.installation)
    }

    func unlink() throws {
        try Self.locationLock.withLock {
            if FileManager.default.fileExists(atPath: bookmarkURL.path) { try FileManager.default.removeItem(at: bookmarkURL) }
        }
    }
}
