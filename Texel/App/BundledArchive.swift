import AppleArchive
import Foundation
import System

/// Support files that ship compressed in the app (`<name>.aar`, LZFSE) and are unpacked the first time a core
/// needs them. The cores read the same files as before; only the download is smaller. The archives are made by
/// the "Pack core data" build phase in project.yml.
enum BundledArchive {
    enum Failure: LocalizedError {
        case unreadable(String)
        var errorDescription: String? {
            switch self {
            case .unreadable(let name): String(format: "Texel couldn't unpack its %@ files. Reinstall Texel to fix this.".localized, name)
            }
        }
    }

    /// True when the app carries `<name>.aar`.
    static func contains(_ name: String) -> Bool {
        Bundle.main.url(forResource: name, withExtension: "aar") != nil
    }

    /// Unpacks `<name>.aar` into `destination`, replacing whatever is there. The files go to a hidden folder
    /// next to `destination` first and are moved into place at the end, so an interrupted unpack never leaves a
    /// half-filled folder behind.
    static func expand(_ name: String, into destination: URL) throws {
        guard let source = Bundle.main.url(forResource: name, withExtension: "aar") else { throw Failure.unreadable(name) }
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".\(destination.lastPathComponent)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }

        try extract(source, to: staging, name: name)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: staging, to: destination)
    }

    private static func extract(_ source: URL, to folder: URL, name: String) throws {
        guard let file = ArchiveByteStream.fileStream(path: FilePath(source.path), mode: .readOnly, options: [],
                                                      permissions: FilePermissions(rawValue: 0o644)) else {
            throw Failure.unreadable(name)
        }
        defer { try? file.close() }
        guard let decompress = ArchiveByteStream.decompressionStream(readingFrom: file) else { throw Failure.unreadable(name) }
        defer { try? decompress.close() }
        guard let decode = ArchiveStream.decodeStream(readingFrom: decompress) else { throw Failure.unreadable(name) }
        defer { try? decode.close() }
        // Owners and flags recorded on the Mac that packed the archive don't apply here.
        guard let extract = ArchiveStream.extractStream(extractingTo: FilePath(folder.path),
                                                        flags: [.ignoreOperationNotPermitted]) else {
            throw Failure.unreadable(name)
        }
        defer { try? extract.close() }
        _ = try ArchiveStream.process(readingFrom: decode, writingTo: extract)
    }
}
