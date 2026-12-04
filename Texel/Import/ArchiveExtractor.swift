import Foundation
import SWCompression
import ZIPFoundation

enum ArchiveKind: String {
    case zip, sevenZip, tar, gzip, xz, bzip2, rar

    /// Identifies an archive by its magic bytes, falling back to the extension.
    static func detect(_ url: URL) -> ArchiveKind? {
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            let head = [UInt8]((try? handle.read(upToCount: 8)) ?? Data())
            if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return .zip }
            if head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZip }
            if head.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return .rar }
            if head.starts(with: [0x1F, 0x8B]) { return .gzip }
            if head.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return .xz }
            if head.starts(with: [0x42, 0x5A, 0x68]) { return .bzip2 }
            if (try? handle.seek(toOffset: 257)) != nil,
               let magic = try? handle.read(upToCount: 5), String(decoding: magic, as: UTF8.self) == "ustar" {
                return .tar
            }
        }
        switch url.pathExtension.lowercased() {
        case "zip", "vpk": return .zip
        case "7z": return .sevenZip
        case "rar": return .rar
        case "tar": return .tar
        case "gz", "tgz": return .gzip
        case "xz", "txz": return .xz
        case "bz2", "tbz", "tbz2": return .bzip2
        default: return nil
        }
    }
}

enum ArchiveError: LocalizedError {
    case passwordRequired
    case failure(String)
    case empty

    var errorDescription: String? {
        switch self {
        case .passwordRequired: "This archive needs a password.".localized
        case .failure(let message): message
        case .empty: "The archive has no files in it.".localized
        }
    }
}

enum ArchiveExtractor {
    /// Unpacks `url` into `destination`. ZIP, 7z, and RAR stream to disk. The other formats are decoded in memory.
    static func extract(_ url: URL, kind: ArchiveKind, to destination: URL, password: String = "") throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        switch kind {
        case .zip, .sevenZip, .rar:
            var message: UnsafeMutablePointer<CChar>?
            let result = texel_extract_archive(url.path, kind.rawValue, destination.path, password, &message)
            defer { free(message) }
            if result == 1 { throw ArchiveError.passwordRequired }
            if result != 0 {
                throw ArchiveError.failure(message.map { String(cString: $0) } ?? "Couldn’t read this archive.")
            }

        case .tar:
            try untar(try Data(contentsOf: url, options: .mappedIfSafe), into: destination)

        case .gzip, .xz, .bzip2:
            let packed = try Data(contentsOf: url, options: .mappedIfSafe)
            let unpacked: Data
            switch kind {
            case .gzip: unpacked = try GzipArchive.unarchive(archive: packed)
            case .xz: unpacked = try XZArchive.unarchive(archive: packed)
            default: unpacked = try BZip2.decompress(data: packed)
            }
            if isTar(unpacked) {
                try untar(unpacked, into: destination)
            } else {
                // A single compressed file: "game.iso.gz" becomes "game.iso".
                try write(unpacked, named: url.deletingPathExtension().lastPathComponent, into: destination)
            }

        }
    }

    /// Extensions of archives a game commonly comes wrapped in. Archives inside archives are opened only when named
    /// like this, so a game's own data files that happen to be ZIPs stay as they are.
    static let nestedExtensions: Set<String> = ["zip", "7z", "rar", "tar", "gz", "tgz", "xz", "txz", "bz2", "tbz", "tbz2", "vpk"]

    /// Opens the archives inside an unpacked archive (a ZIP of ZIPs, a 7z holding a RAR), up to `levels` deep and at
    /// most `limit` of them. Each opens into a folder beside it named after it, and the inner archive is then deleted
    /// to free its space. Game folders (Vita, Wii U) are left alone. An inner archive that can't be read is left in
    /// place and reported; one that needs a password other than `password` throws `passwordRequired`.
    @discardableResult
    static func extractNested(in folder: URL, password: String, levels: Int = 3, limit: Int = 64) throws -> (opened: Int, problems: [String]) {
        let fm = FileManager.default
        var opened = 0
        var problems: [String] = []
        var failed = Set<URL>()
        for _ in 0..<levels {
            let inner = nestedArchives(in: folder).filter { !failed.contains($0) }
            if inner.isEmpty { break }
            for file in inner {
                guard opened < limit, let kind = ArchiveKind.detect(file) else { continue }
                let destination = uniqueFolder(named: file.deletingPathExtension().lastPathComponent, beside: file)
                do {
                    try extract(file, kind: kind, to: destination, password: password)
                    try? fm.removeItem(at: file)
                    opened += 1
                } catch ArchiveError.passwordRequired {
                    throw ArchiveError.passwordRequired
                } catch {
                    try? fm.removeItem(at: destination)
                    failed.insert(file)
                    problems.append("\(file.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
        return (opened, problems)
    }

    /// Archive files under `folder`, not looking inside game folders.
    static func nestedArchives(in folder: URL) -> [URL] {
        let fm = FileManager.default
        if RomIdentifier.launchFile(inGameFolder: folder) != nil
            || fm.fileExists(atPath: folder.appendingPathComponent("sce_sys/param.sfo").path) { return [] }
        let items = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var found: [URL] = []
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where !item.path.contains("__MACOSX") {
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                found += nestedArchives(in: item)
            } else if nestedExtensions.contains(item.pathExtension.lowercased()), !RomIdentifier.isRom(item) {
                found.append(item)
            }
        }
        return found
    }

    private static func uniqueFolder(named name: String, beside file: URL) -> URL {
        let parent = file.deletingLastPathComponent()
        let base = name.isEmpty ? "Archive" : name
        var candidate = parent.appendingPathComponent(base, isDirectory: true)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(base) \(number)", isDirectory: true)
            number += 1
        }
        return candidate
    }

    private static func isTar(_ data: Data) -> Bool {
        guard data.count > 262 else { return false }
        return String(decoding: data.subdata(in: 257..<262), as: UTF8.self) == "ustar"
    }

    private static func untar(_ data: Data, into destination: URL) throws {
        for entry in try TarContainer.open(container: data) where entry.info.type == .regular {
            guard let content = entry.data else { continue }
            try write(content, named: entry.info.name, into: destination)
        }
    }

    /// Writes one entry, dropping any path component that would escape the destination.
    private static func write(_ data: Data, named name: String, into destination: URL) throws {
        let parts = name.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map(String.init)
            .filter { $0 != ".." && $0 != "." && !$0.isEmpty }
        guard !parts.isEmpty else { return }
        let target = parts.reduce(destination) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target)
    }
}
