import Foundation
import UIKit

/// One saved moment of a game: the core's state plus a screenshot and the time it was taken.
struct SaveSlot: Identifiable, Hashable {
    enum Kind: String { case manual, auto }

    let gameID: UUID
    let kind: Kind
    let index: Int
    let date: Date

    var id: String { "\(kind.rawValue)-\(index)" }
    var stateURL: URL { SaveStateStore.url(gameID, kind, index, "state") }
    var thumbnailURL: URL { SaveStateStore.url(gameID, kind, index, "png") }
    var thumbnail: UIImage? { UIImage(contentsOfFile: thumbnailURL.path) }
}

/// Save states on disk, under Application Support/States/<game id>/.
/// Manual slots are numbered by the player. Auto slots are a separate series, reserved for the rewind timeline.
enum SaveStateStore {
    static func directory(for gameID: UUID) -> URL {
        let fm = FileManager.default
        let url = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("States", isDirectory: true)
            .appendingPathComponent(gameID.uuidString, isDirectory: true)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    fileprivate static func url(_ gameID: UUID, _ kind: SaveSlot.Kind, _ index: Int, _ ext: String) -> URL {
        directory(for: gameID).appendingPathComponent("\(kind.rawValue)-\(index).\(ext)")
    }

    /// Every slot of one kind, newest first.
    static func slots(for gameID: UUID, kind: SaveSlot.Kind = .manual) -> [SaveSlot] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = (try? fm.contentsOfDirectory(at: directory(for: gameID), includingPropertiesForKeys: Array(keys))) ?? []
        return files.compactMap { file -> SaveSlot? in
            guard file.pathExtension == "state" else { return nil }
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-")
            guard parts.count == 2, parts[0] == kind.rawValue, let index = Int(parts[1]) else { return nil }
            guard let values = try? file.resourceValues(forKeys: keys), (values.fileSize ?? 0) > 0 else { return nil }
            let date = values.contentModificationDate ?? Date()
            return SaveSlot(gameID: gameID, kind: kind, index: index, date: date)
        }
        .sorted { $0.date > $1.date }
    }

    @discardableResult
    static func write(_ state: Data, thumbnail: CGImage?, gameID: UUID, kind: SaveSlot.Kind = .manual, index: Int) -> SaveSlot? {
        guard !state.isEmpty else { return nil }
        do {
            let file = url(gameID, kind, index, "state")
            let writeID = state.count > largeState ? UUID() : nil
            // The app can be suspended or killed immediately after the save confirmation.
            // Publish a usable state first, including when replacing an existing slot.
            try pendingLock.withLock {
                try state.write(to: file, options: .atomic)
                pending[file] = writeID
            }
            if let writeID {
                packQueue.async {
                    guard pendingLock.withLock({ pending[file] == writeID }) else { return }
                    let staging = FileManager.default.temporaryDirectory.appendingPathComponent(writeID.uuidString)
                    defer {
                        try? FileManager.default.removeItem(at: staging)
                        pendingLock.withLock {
                            if pending[file] == writeID { pending[file] = nil }
                        }
                    }
                    guard let compressed = packed(state),
                          (try? compressed.write(to: staging)) != nil else { return }
                    pendingLock.withLock {
                        guard pending[file] == writeID else { return }
                        // rename atomically replaces the raw file or leaves it intact on failure.
                        _ = rename(staging.path, file.path)
                    }
                }
            }
            if let thumbnail, let png = UIImage(cgImage: thumbnail).pngData() {
                try? png.write(to: url(gameID, kind, index, "png"), options: .atomic)
            }
            return SaveSlot(gameID: gameID, kind: kind, index: index, date: Date())
        } catch {
            return nil
        }
    }

    static func read(_ slot: SaveSlot) -> Data? {
        guard let data = try? Data(contentsOf: slot.stateURL, options: .mappedIfSafe), !data.isEmpty else { return nil }
        for (magic, algorithm) in [(lz4Magic, NSData.CompressionAlgorithm.lz4), (lzfseMagic, .lzfse)] where data.starts(with: magic) {
            return try? (data.dropFirst(magic.count) as NSData).decompressed(using: algorithm) as Data
        }
        return data
    }

    /// Large states (a Wii state is over 100 MB, mostly memory that compresses well) are stored compressed.
    /// Small ones are left alone so cartridge systems save instantly.
    private static let largeState = 8 << 20
    private static let lz4Magic = Data("TXL4".utf8)
    private static let lzfseMagic = Data("TXLZ".utf8)
    private static let packQueue = DispatchQueue(label: "texel.states.pack", qos: .utility)
    private static let pendingLock = NSLock()
    /// States whose compressed file is still being written, by file.
    private static var pending: [URL: UUID] = [:]

    static func finishWritesForSync() throws {
        packQueue.sync {}
        if pendingLock.withLock({ !pending.isEmpty }) {
            throw SyncProblem("A new save started during sync. Try again when the game finishes saving.")
        }
    }

    private static func packed(_ state: Data) -> Data? {
        let began = CFAbsoluteTimeGetCurrent()
        guard let squeezed = try? (state as NSData).compressed(using: .lz4) as Data, squeezed.count + lz4Magic.count < state.count else { return nil }
        #if DEBUG
        NSLog("texel-emu state packed %d -> %d bytes in %.0f ms", state.count, squeezed.count, (CFAbsoluteTimeGetCurrent() - began) * 1000)
        #endif
        return lz4Magic + squeezed
    }

    static func delete(_ slot: SaveSlot) {
        pendingLock.withLock {
            pending[slot.stateURL] = nil
            try? FileManager.default.removeItem(at: slot.stateURL)
            try? FileManager.default.removeItem(at: slot.thumbnailURL)
        }
    }

    /// Where a game's battery save (cartridge memory) is kept.
    static func batterySaveURL(for gameID: UUID) -> URL {
        let fm = FileManager.default
        let folder = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Saves", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(gameID.uuidString + ".sav")
    }
}
