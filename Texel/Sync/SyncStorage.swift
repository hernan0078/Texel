import Foundation

struct CloudObject {
    var name: String
    var id: String
    var revision: String?
}

protocol SyncStorage {
    func list() async throws -> [CloudObject]
    func download(_ object: CloudObject, to destination: URL) async throws
    func upload(_ file: URL, name: String, replacing object: CloudObject?) async throws -> CloudObject
    func remove(_ object: CloudObject) async throws
}

/// iCloud Drive and Files providers grant access to the directory the player picks on each device.
final class FolderSyncStorage: SyncStorage {
    private let parent: URL
    private let scoped: Bool
    private var root: URL { parent.lastPathComponent == "Texel Sync" ? parent : parent.appendingPathComponent("Texel Sync", isDirectory: true) }
    private let fm = FileManager.default

    init(bookmark: Data) throws {
        var stale = false
        parent = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw SyncProblem("Reconnect your sync folder in Cloud Sync settings.") }
        scoped = parent.startAccessingSecurityScopedResource()
        guard scoped else { throw SyncProblem("Choose your sync folder again in Cloud Sync settings.") }
    }

    init(directory: URL) { parent = directory; scoped = false }
    deinit { if scoped { parent.stopAccessingSecurityScopedResource() } }

    private func coordinate<T>(_ url: URL, writing options: NSFileCoordinator.WritingOptions? = nil,
                               access: (URL) throws -> T) throws -> T {
        try Task.checkCancellation()
        var error: NSError?
        var result: Result<T, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        if let options {
            coordinator.coordinate(writingItemAt: url, options: options, error: &error) { location in result = Result { try access(location) } }
        } else {
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { location in result = Result { try access(location) } }
        }
        if let error { throw error }
        guard let result else { throw SyncProblem("The Files provider could not open the sync folder.") }
        return try result.get()
    }

    func list() async throws -> [CloudObject] {
        if !fm.fileExists(atPath: root.path) {
            try coordinate(root, writing: .forMerging) { try fm.createDirectory(at: $0, withIntermediateDirectories: true) }
        }
        return try coordinate(root) { url in
            guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw SyncProblem("Choose a sync folder without a symbolic link.")
            }
            return try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isSymbolicLinkKey], options: []).compactMap { file in
                guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { return nil }
                var name = file.lastPathComponent
                // Evicted iCloud Drive documents can be listed as .<name>.icloud.
                if name.hasPrefix("."), name.hasSuffix(".icloud") { name = String(name.dropFirst().dropLast(7)) }
                return CloudObject(name: name, id: name, revision: nil)
            }
        }
    }

    func download(_ object: CloudObject, to destination: URL) async throws {
        let file = root.appendingPathComponent(object.name)
        if fm.isUbiquitousItem(at: file) { try fm.startDownloadingUbiquitousItem(at: file) }
        try coordinate(file) { url in
            guard try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true,
                  !((try url.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink ?? false) else {
                throw SyncProblem("The cloud item is not a regular file.")
            }
            try fm.copyItem(at: url, to: destination)
        }
    }

    func upload(_ file: URL, name: String, replacing object: CloudObject?) async throws -> CloudObject {
        let target = root.appendingPathComponent(name)
        try coordinate(target, writing: .forReplacing) { url in
            // Stage beside the destination so a full disk or interruption leaves the published file intact.
            let staging = url.deletingLastPathComponent().appendingPathComponent(".upload-" + UUID().uuidString)
            defer { try? fm.removeItem(at: staging) }
            try fm.copyItem(at: file, to: staging)
            if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: staging) }
            else { try fm.moveItem(at: staging, to: url) }
        }
        return CloudObject(name: name, id: name, revision: nil)
    }

    func remove(_ object: CloudObject) async throws {
        let file = root.appendingPathComponent(object.name)
        try coordinate(file, writing: .forDeleting) {
            try fm.removeItem(at: $0)
        }
    }
}
