import Foundation

/// Reads the public headers of a 3DS game file to tell whether its contents are encrypted. Texel's 3DS engine
/// (Azahar) refuses encrypted games ("Encrypted NCCH are not supported"), so an encrypted copy gets an explanation
/// instead of a failed start.
enum N3DSContent {
    enum Encryption: Equatable { case decrypted, encrypted }

    /// Nil when the file isn't a cartridge image (.3ds/.cci), a program (.cxi/.app) or a .cia Texel can read, or when
    /// the headers can't be read; those start as before.
    static func encryption(of url: URL) -> Encryption? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            guard (try? file.seek(toOffset: offset)) != nil, let data = try? file.read(upToCount: count), data.count == count else { return nil }
            return data
        }
        func ncch(at offset: UInt64) -> Encryption? {
            guard let header = read(offset, 0x200), header[0x100..<0x104] == Data("NCCH".utf8) else { return nil }
            // NCCH flags[7] bit 2 is NoCrypto: set on decrypted copies.
            return header[0x188 + 7] & 0x04 != 0 ? .decrypted : .encrypted
        }
        guard let head = read(0, 0x200) else { return nil }
        if head[0x100..<0x104] == Data("NCSD".utf8) {
            let partition = UInt64(head.le32(0x120)) * 0x200
            return ncch(at: partition)
        }
        if head[0x100..<0x104] == Data("NCCH".utf8) { return ncch(at: 0) }
        // CIA: header, certificates, ticket, TMD, then the contents, each aligned to 64 bytes. A content encrypted with
        // its title key doesn't show the NCCH magic at all.
        let headerSize = UInt64(head.le32(0))
        guard headerSize == 0x2020 else { return nil }
        func align(_ value: UInt64) -> UInt64 { (value + 63) & ~63 }
        let certificates = align(headerSize)
        let ticket = align(certificates + UInt64(head.le32(0x08)))
        let tmd = align(ticket + UInt64(head.le32(0x0C)))
        let content = align(tmd + UInt64(head.le32(0x10)))
        if let state = ncch(at: content) { return state }
        return read(content, 0x200) == nil ? nil : .encrypted
    }

    static func isEncrypted(_ url: URL) -> Bool { encryption(of: url) == .encrypted }
}

private extension Data {
    func le32(_ i: Int) -> UInt32 {
        UInt32(self[startIndex + i]) | UInt32(self[startIndex + i + 1]) << 8 | UInt32(self[startIndex + i + 2]) << 16 | UInt32(self[startIndex + i + 3]) << 24
    }
}
