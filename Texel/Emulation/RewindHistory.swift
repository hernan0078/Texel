import CoreGraphics
import Foundation

/// Frame-aligned checkpoints. A snapshot stays immutable while the player scrubs.
final class RewindHistory {
    struct Entry {
        let frame: Int
        let time: Double
        let image: CGImage?
        fileprivate let bytes: Data
        fileprivate let compressed: Bool

        func restoreData() -> Data? {
            guard compressed else { return bytes }
            guard let decoded = try? (bytes as NSData).decompressed(using: .lz4) else { return nil }
            return decoded as Data
        }

        fileprivate var cost: Int { bytes.count + (image.map { $0.bytesPerRow * $0.height } ?? 0) }
    }

    static let interval = 15
    static let budget = 160 << 20
    // Mupen64Plus requests a fixed buffer a little over 16 MiB.
    static let largestState = 20 << 20
    static let maximumEntries = 120

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var bytesUsed = 0
    private var unavailable = false

    var isUnavailable: Bool { lock.withLock { unavailable } }
    func snapshot() -> [Entry] { lock.withLock { entries } }

    func append(_ state: Data, image: CGImage?, frame: Int, fps: Double) {
        guard state.count <= Self.largestState else {
            lock.withLock { unavailable = true }
            return
        }
        var bytes = state
        if state.count >= 65536, let packed = try? (state as NSData).compressed(using: .lz4), packed.length < state.count {
            bytes = packed as Data
        }
        let entry = Entry(frame: frame, time: Double(frame) / fps, image: image.flatMap(Self.preview),
                          bytes: bytes, compressed: bytes.count < state.count)
        lock.withLock {
            entries.append(entry)
            bytesUsed += entry.cost
            while bytesUsed > Self.budget || entries.count > Self.maximumEntries {
                bytesUsed -= entries.removeFirst().cost
            }
        }
    }

    private static func preview(_ image: CGImage) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > 320 else { return image }
        let width = max(1, image.width * 320 / longest), height = max(1, image.height * 320 / longest)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    func keep(through frame: Int) {
        lock.withLock {
            while let last = entries.last, last.frame > frame {
                bytesUsed -= entries.removeLast().cost
            }
        }
    }

    func clear() {
        lock.withLock { entries.removeAll(); bytesUsed = 0; unavailable = false }
    }
}
