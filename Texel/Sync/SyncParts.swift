import Foundation

/// A foreground session can end halfway through a disc image. Completed parts can be reused on
/// either side of the transfer. Only the verified, reassembled file enters the game library.
struct SyncParts {
    static let size: Int64 = 32 << 20
    let name: String
    let blob: SyncBlob
    var count: Int { blob.size == 0 ? 1 : Int((blob.size - 1) / Self.size + 1) }
    func name(_ index: Int) -> String { count == 1 ? name : name + ".part-" + String(index) }
    func length(_ index: Int) -> Int64 { min(Self.size, blob.size - Int64(index) * Self.size) }

    static func copy(_ bytes: Int64, from input: FileHandle, to output: FileHandle) throws {
        var left = bytes
        while left > 0 {
            try Task.checkCancellation()
            let data = try autoreleasepool { try input.read(upToCount: Int(min(1 << 20, left))) }
            guard let data, !data.isEmpty else { throw SyncProblem("A transfer ended before the entire file arrived.") }
            try output.write(contentsOf: data)
            left -= Int64(data.count)
        }
    }
}
