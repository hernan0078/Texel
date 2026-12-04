import Foundation

/// Texel › Import in the Files app. iOS lists an app's folder in Files only once its Documents folder holds
/// something, so Texel makes this folder at launch. Whatever the player copies into it is offered in the import
/// flow the next time Texel becomes active, and deleted from here once it has been added to the library.
enum ImportFolder {
    static var url: URL { URL.documentsDirectory.appending(path: "Import", directoryHint: .isDirectory) }

    private static let offeredKey = "texel.importFolder.offered"

    static func prepare() {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Files and folders waiting in Import that haven't been offered yet. Each is offered once (by name and size),
    /// so closing the import flow without adding doesn't reopen it every time Texel comes back.
    static func takeWaiting() -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
                                                      options: [.skipsHiddenFiles]) else { return [] }
        var offered = Set(UserDefaults.standard.stringArray(forKey: offeredKey) ?? [])
        // Forget entries whose file is gone, so a file copied in again later is offered again.
        let present = Set(items.map(signature))
        offered.formIntersection(present)
        let waiting = items.filter { !offered.contains(signature($0)) && !isStillCopying($0) }
        offered.formUnion(waiting.map(signature))
        UserDefaults.standard.set(Array(offered), forKey: offeredKey)
        return waiting.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Deletes the items in Import that the import flow added (matched by the source names it reports).
    static func removeImported(_ sources: Set<String>) {
        guard !sources.isEmpty,
              let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return }
        for item in items where sources.contains(item.lastPathComponent) {
            try? FileManager.default.removeItem(at: item)
        }
    }

    private static func signature(_ item: URL) -> String {
        let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return "\(item.lastPathComponent)|\(size)"
    }

    /// Files mid-copy from the Files app are still being written; give them until the next time Texel opens.
    private static func isStillCopying(_ item: URL) -> Bool {
        guard let modified = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
        return Date().timeIntervalSince(modified) < 3
    }
}
