import Foundation
import zlib

/// Reads the few logical bytes needed to identify a disc, including CISO v1 images.
final class DiscImageReader {
    private struct CISO {
        let length: UInt64
        let blockSize: Int
        let indexStart: UInt64
        let dataStart: UInt64
        let shift: UInt8
    }

    private let handle: FileHandle
    private let fileSize: UInt64
    private let ciso: CISO?
    private var lastBlock: (number: UInt64, bytes: Data)?

    init?(url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url),
              let size = try? file.seekToEnd() else { return nil }
        handle = file
        fileSize = size
        guard let header = Self.read(file, at: 0, count: 24), header.starts(with: "CISO".utf8) else {
            ciso = nil
            return
        }
        let block = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self)) })
        let length = header.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        let headerSize = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        let start = UInt64(headerSize == 0 ? 24 : headerSize)
        guard header[20] <= 1, header[21] <= 31, start >= 24, start < size,
              length > 0, block.nonzeroBitCount == 1, (2048...(16 << 20)).contains(block) else { return nil }
        let blocks = (length - 1) / UInt64(block) + 1
        guard blocks + 1 <= (size - start) / 4 else { return nil }
        ciso = CISO(length: length, blockSize: block, indexStart: start, dataStart: start + (blocks + 1) * 4, shift: header[21])
    }

    func read(at offset: UInt64, count: Int) -> Data? {
        let length = ciso?.length ?? fileSize
        guard count >= 0, offset <= length, UInt64(count) <= length - offset else { return nil }
        guard let ciso else { return Self.read(handle, at: offset, count: count) }
        var result = Data()
        while result.count < count {
            let position = offset + UInt64(result.count)
            let number = position / UInt64(ciso.blockSize)
            let start = Int(position % UInt64(ciso.blockSize))
            if lastBlock?.number != number {
                guard let bytes = block(number, in: ciso) else { return nil }
                lastBlock = (number, bytes)
            }
            guard let bytes = lastBlock?.bytes, start < bytes.count else { return nil }
            result.append(bytes[start..<min(bytes.count, start + count - result.count)])
        }
        return result
    }

    private static func read(_ file: FileHandle, at offset: UInt64, count: Int) -> Data? {
        guard (try? file.seek(toOffset: offset)) != nil,
              let data = try? file.read(upToCount: count), data.count == count else { return nil }
        return data
    }

    private func block(_ number: UInt64, in image: CISO) -> Data? {
        guard let indexes = Self.read(handle, at: image.indexStart + number * 4, count: 8) else { return nil }
        let entry = indexes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        let next = indexes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        let start = UInt64(entry & 0x7fff_ffff) << image.shift
        let end = UInt64(next & 0x7fff_ffff) << image.shift
        let needed = Int(min(UInt64(image.blockSize), image.length - number * UInt64(image.blockSize)))
        guard start >= image.dataStart, start < end, end <= fileSize else { return nil }
        if entry & 0x8000_0000 != 0 {
            guard UInt64(needed) <= end - start else { return nil }
            return Self.read(handle, at: start, count: needed)
        }

        let compressedCount = Int(min(end - start, UInt64(compressBound(uLong(image.blockSize)))))
        guard let input = Self.read(handle, at: start, count: compressedCount) else { return nil }
        var output = Data(count: image.blockSize)
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        let status = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destination.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out >= needed else { return nil }
        return output.prefix(needed)
    }
}
