import Foundation

/// Identity from the public PARAM.SFO in a Vita game folder or a retail PKG header.
struct VitaContent {
    let title: String
    let titleID: String
    let contentID: String?

    private static let maxSFOSize = 256 * 1024

    static func at(_ file: URL) -> VitaContent? {
        file.pathExtension.lowercased() == "pkg" ? inPackage(file) : inFolder(file.deletingLastPathComponent())
    }

    /// The retail content ID also supplies the Vita3K license directory and filename.
    static func matchesContentID(_ id: String, titleID: String) -> Bool {
        let b = Array(id.utf8)
        return b.count == 36 && b[6] == 45 && b[16] == 95 && b[19] == 45
            && String(decoding: b[7..<16], as: UTF8.self) == titleID
            && b.allSatisfy { (65...90).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }

    static func needsInstaller(_ file: URL) -> Bool {
        file.pathExtension.lowercased() == "pkg" || FileManager.default.fileExists(
            atPath: file.deletingLastPathComponent().appendingPathComponent("sce_pfs/files.db").path)
    }

    /// The first outstanding boot stage for content the library accepted. A protected game folder is decrypted on the
    /// phone (`VitaDecryption`) once it has its license and the player's Vita keys; until then this says what's missing.
    static func launchMessage(for file: URL, license: VitaLicenseStore.Source?,
                              hasKeys: Bool = FileManager.default.fileExists(atPath: SystemFile.vitaKeysFile.path)) -> String {
        if file.pathExtension.lowercased() == "pkg" {
            let status = license == nil ? "You can attach your license to this encrypted Vita package." : "Texel found a matching license for this Vita package."
            return status.localized + " " + "Texel can't install PlayStation Store packages yet. Install it on your Vita or in Vita3K and import the installed game folder; if that folder is still protected, Texel decrypts it on your iPhone with your Vita keys.".localized
        }
        if FileManager.default.fileExists(atPath: file.deletingLastPathComponent().appendingPathComponent("sce_pfs/files.db").path) {
            let status: String = switch license {
            case .included: "Texel found the license included with this game."
            case .attached: "Texel found the license you attached to this game."
            case nil: "This game is protected. Attach its license above (its work.bin file or zRIF code)."
            }
            let next: String = if !hasKeys {
                "To play it, add your Vita keys file (vita_keys.txt) in Settings › System files › PlayStation Vita. Texel never includes or downloads keys. Then press Play: Texel decrypts the game on your iPhone once, which takes a few minutes."
            } else if license == nil {
                "Your Vita keys are installed. Once the license is attached, press Play and Texel decrypts the game on your iPhone."
            } else {
                "Press Play: Texel decrypts the game on your iPhone the first time, using your Vita keys. It takes a few minutes and needs free space for the game's largest file."
            }
            return status.localized + " " + next.localized + " " + "A copy decrypted on your Vita or in Vita3K also works.".localized
        }
        return "Texel can run Vita programs that draw to the display framebuffer.".localized
    }

    /// Artwork every Vita game carries in its own folder: the square LiveArea icon as the box, and the wide
    /// background (`pic0.png`, or the LiveArea's `bg0.png`) as the wide art and banner. Encrypted packages keep these
    /// inside their payload, so only installed folders have them. Each image comes back normalized as JPEG.
    static func packageArt(for file: URL) -> [ArtKind: Data] {
        let system = file.deletingLastPathComponent().appendingPathComponent("sce_sys", isDirectory: true)
        func image(_ paths: [String]) -> Data? {
            for path in paths {
                let url = system.appendingPathComponent(path)
                guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0, size <= 8 << 20,
                      let data = try? Data(contentsOf: url), let jpeg = CoverFiles.normalized(data) else { continue }
                return jpeg
            }
            return nil
        }
        var art: [ArtKind: Data] = [:]
        art[.box] = image(["icon0.png"])
        if let wide = image(["pic0.png", "livearea/contents/bg0.png", "livearea/contents/bg.png"]) {
            art[.wide] = wide
            art[.hero] = wide
        }
        return art
    }

    static func inFolder(_ folder: URL) -> VitaContent? {
        let executable = folder.appendingPathComponent("eboot.bin")
        guard (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let sfo = folder.appendingPathComponent("sce_sys/param.sfo")
        guard let file = try? FileHandle(forReadingFrom: sfo) else { return nil }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: maxSFOSize + 1), bytes.count <= maxSFOSize else { return nil }
        return parseSFO(bytes)
    }

    /// The metadata table and the SFO are outside the encrypted package payload.
    static func inPackage(_ url: URL) -> VitaContent? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            guard (try? file.seek(toOffset: offset)) != nil,
                  let bytes = try? file.read(upToCount: count), bytes.count == count else { return nil }
            return bytes
        }
        guard let length = try? file.seekToEnd(), let header = read(0, 128),
              header.starts(with: [0x7f, 0x50, 0x4b, 0x47]), header[7] == 2,
              header.be64(0x18) == length else { return nil }
        let payload = header.be64(0x20)
        var offset = UInt64(header.be32(8))
        let end = offset + UInt64(header.be32(0x10))
        let entries = header.be32(12)
        guard entries <= 256, offset >= 128, offset <= end, end <= payload,
              payload <= length, header.be64(0x28) <= length - payload else { return nil }
        var contentType: UInt32?
        var sfoRange: (UInt64, Int)?
        for _ in 0..<entries {
            guard end - offset >= 8, let entry = read(offset, 8) else { return nil }
            let key = entry.be32(0)
            let size = UInt64(entry.be32(4))
            offset += 8
            guard size <= end - offset else { return nil }
            if key == 2, size == 4, let value = read(offset, 4) {
                contentType = value.be32(0)
            } else if key == 0x0e, size >= 8, let value = read(offset, 8) {
                sfoRange = (UInt64(value.be32(0)), Int(value.be32(4)))
            }
            offset += size
        }
        guard contentType == 0x15, let (start, size) = sfoRange,
              size > 0, size <= maxSFOSize, start >= end, start <= payload,
              UInt64(size) <= payload - start, let sfo = read(start, size), let identity = parseSFO(sfo),
              let id = String(bytes: header[48..<96].prefix(while: { $0 != 0 }), encoding: .ascii),
              matchesContentID(id, titleID: identity.titleID), identity.contentID == nil || identity.contentID == id else { return nil }
        return VitaContent(title: identity.title, titleID: identity.titleID, contentID: id)
    }

    private static func parseSFO(_ bytes: Data) -> VitaContent? {
        guard bytes.count >= 20, bytes.starts(with: [0, 0x50, 0x53, 0x46]) else { return nil }
        let keys = Int(bytes.le32(8)), values = Int(bytes.le32(12)), count = Int(bytes.le32(16))
        guard keys >= 20, keys <= values, values <= bytes.count, count <= (keys - 20) / 16 else { return nil }
        var fields: [String: String] = [:]
        for index in 0..<count {
            let entry = 20 + index * 16
            guard bytes.le16(entry + 2) == 0x0204 else { continue }
            let key = keys + Int(bytes.le16(entry))
            let value = values + Int(bytes.le32(entry + 12))
            let size = Int(bytes.le32(entry + 4))
            guard key < values, value <= bytes.count, size > 0, size <= bytes.count - value,
                  let terminator = bytes[key..<min(values, key + 128)].firstIndex(of: 0),
                  let name = String(data: bytes[key..<terminator], encoding: .utf8) else { return nil }
            if ["TITLE", "TITLE_ID", "CATEGORY", "CONTENT_ID"].contains(name) {
                fields[name] = String(bytes: bytes[value..<value + size].prefix(while: { $0 != 0 }), encoding: .utf8)
            }
        }
        guard fields["CATEGORY"] == "gd", let titleID = fields["TITLE_ID"], !titleID.isEmpty,
              let title = fields["TITLE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        let contentID = fields["CONTENT_ID"].flatMap { matchesContentID($0, titleID: titleID) ? $0 : nil }
        return VitaContent(title: title, titleID: titleID, contentID: contentID)
    }
}

private extension Data {
    func le16(_ i: Int) -> UInt16 { UInt16(self[i]) | UInt16(self[i + 1]) << 8 }
    func le32(_ i: Int) -> UInt32 { UInt32(le16(i)) | UInt32(le16(i + 2)) << 16 }
    func be32(_ i: Int) -> UInt32 {
        UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
    func be64(_ i: Int) -> UInt64 { UInt64(be32(i)) << 32 | UInt64(be32(i + 4)) }
}
