import Foundation
import ZIPFoundation

extension VitaSystemFiles {
    private static let volumes: Set<String> = ["vs0", "sa0", "pd0"]

    enum ImportError: LocalizedError {
        case updatePackage, multipleRoots, invalidEntry

        var errorDescription: String? {
            switch self {
            case .updatePackage:
                "Open this .PUP with File → Install Firmware in Vita3K on your Mac. Then import the installed system folder or its ZIP into Texel.".localized
            case .multipleRoots:
                "This ZIP contains more than one Vita installation. Choose a ZIP containing one system folder.".localized
            case .invalidEntry:
                "A file in this firmware installation is damaged or has an invalid path.".localized
            }
        }
    }

    func installLinked() throws -> Installation {
        let linked = try access()
        return try withExtendedLifetime(linked) { try install(from: linked.root) }
    }

    /// Publish only a fully copied and validated installation. Each game session keeps
    /// its original root even if another installation finishes while the game is open.
    @discardableResult
    func install(from source: URL) throws -> Installation {
        let fm = FileManager.default
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let id = UUID(), root = installsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            var parent = installsDirectory, attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try parent.setResourceValues(attributes)
            var coordinationError: NSError?
            var copied: Result<Void, Error>?
            NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { url in
                copied = Result {
                    if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                        try copyVolumes(from: inspect(url).root, to: root)
                    } else if url.pathExtension.lowercased() == "pup" {
                        throw ImportError.updatePackage
                    } else {
                        try unpackVolumes(from: url, to: root)
                    }
                }
            }
            if let coordinationError { throw coordinationError }
            guard let copied else { throw CocoaError(.fileReadUnknown) }
            try copied.get()
            let installation = try inspect(root).installation
            try selectInstall(id)
            return installation
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    private func copyVolumes(from source: URL, to root: URL) throws {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        for volume in Self.volumes {
            let dir = source.appendingPathComponent(volume), output = root.appendingPathComponent(volume)
            guard fm.fileExists(atPath: dir.path) else { continue }
            let info = try dir.resourceValues(forKeys: keys)
            guard info.isDirectory == true, info.isSymbolicLink != true else { throw ImportError.invalidEntry }
            try fm.createDirectory(at: output, withIntermediateDirectories: false)
            var listingError: Error?
            guard let entries = fm.enumerator(at: dir, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles,
                                              errorHandler: { _, error in listingError = error; return false }) else {
                throw CocoaError(.fileReadUnknown)
            }
            for case let item as URL in entries {
                let info = try item.resourceValues(forKeys: keys)
                guard info.isSymbolicLink != true else { throw ImportError.invalidEntry }
                let relative = item.pathComponents.dropFirst(dir.pathComponents.count).joined(separator: "/")
                let target = output.appendingPathComponent(relative)
                if info.isDirectory == true { try fm.createDirectory(at: target, withIntermediateDirectories: true) }
                else if info.isRegularFile == true { try fm.copyItem(at: item, to: target) }
                else { throw ImportError.invalidEntry }
            }
            if let listingError { throw listingError }
        }
    }

    private func unpackVolumes(from source: URL, to root: URL) throws {
        let archive = try Archive(url: source, accessMode: .read)
        var prefix: [Substring]?
        for entry in archive where entry.type == .file && entry.path.lowercased().hasSuffix(".suprx") {
            let path = entry.path.split(separator: "/")
            guard path.count >= 4, path.dropLast().suffix(3).elementsEqual(["vs0", "sys", "external"]),
                  !path.contains("__MACOSX"), !path.contains(where: { $0.hasPrefix(".") }) else { continue }
            let candidate = Array(path.dropLast(4))
            if let prefix, prefix != candidate { throw ImportError.multipleRoots }
            prefix = candidate
        }
        guard let prefix else { throw SelectionError.missingFirmware }
        for entry in archive {
            let path = entry.path.split(separator: "/")
            guard path.starts(with: prefix) else { continue }
            let relative = path.dropFirst(prefix.count)
            guard let volume = relative.first, Self.volumes.contains(String(volume)) else { continue }
            guard !entry.path.hasPrefix("/"), !entry.path.contains("\\"), !entry.path.utf8.contains(0),
                  !path.contains(".."), entry.type != .symlink else { throw ImportError.invalidEntry }
            guard !relative.contains(where: { $0.hasPrefix(".") }), entry.type == .file else { continue }
            let target = root.appendingPathComponent(relative.joined(separator: "/"))
            let checksum = try archive.extract(entry, to: target)
            guard checksum == entry.checksum else { throw ImportError.invalidEntry }
        }
    }
}
