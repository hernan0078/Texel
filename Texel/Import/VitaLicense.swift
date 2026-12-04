import Foundation
import zlib

enum VitaLicenseError: LocalizedError {
    case invalidFile, invalidCode, wrongGame, missingIdentity

    var errorDescription: String? {
        switch self {
        case .invalidFile: "Choose a 512-byte Vita .rif or work.bin license file.".localized
        case .invalidCode: "This text could not be read as a Vita zRIF license.".localized
        case .wrongGame: "This license belongs to another game or edition.".localized
        case .missingIdentity: "This game does not have a retail Vita content ID.".localized
        }
    }
}

struct VitaLicenseStore {
    enum Source { case attached, included }
    struct Match {
        let file: URL
        let source: Source
        let skuFlag: UInt32
    }

    // Vita3K reads ux0/license/<title ID>/<content ID>.rif.
    let root: URL
    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("System/vita3k/ux0/license", isDirectory: true)) {
        self.root = root
    }

    private func destination(for game: VitaContent) throws -> URL {
        guard let id = game.contentID, VitaContent.matchesContentID(id, titleID: game.titleID) else {
            throw VitaLicenseError.missingIdentity
        }
        return root.appendingPathComponent(game.titleID, isDirectory: true).appendingPathComponent(id + ".rif")
    }

    private func read(_ file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 513), data.count == 512 else { throw VitaLicenseError.invalidFile }
        return data
    }

    private func check(_ data: Data, for game: VitaContent) throws {
        guard data.count == 512 else { throw VitaLicenseError.invalidFile }
        let field = data[0x10..<0x40]
        guard let nul = field.firstIndex(of: 0),
              let id = String(bytes: field[..<nul], encoding: .ascii), id.count == 36 else { throw VitaLicenseError.invalidFile }
        guard id == game.contentID else { throw VitaLicenseError.wrongGame }
    }

    func resolve(for game: VitaContent, launchFile: URL) -> Match? {
        guard let attached = try? destination(for: game) else { return nil }
        var candidates: [(URL, Source)] = [(attached, .attached)]
        if launchFile.lastPathComponent.lowercased() == "eboot.bin" {
            candidates.append((launchFile.deletingLastPathComponent().appendingPathComponent("sce_sys/package/work.bin"), .included))
        }
        for (file, source) in candidates {
            guard let data = try? read(file), (try? check(data, for: game)) != nil else { continue }
            let skuFlag = data[0xfc..<0x100].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return Match(file: file, source: source, skuFlag: skuFlag)
        }
        return nil
    }

    func attach(file: URL, to game: VitaContent) throws {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        try install(read(file), for: game)
    }

    func attach(code: String, to game: VitaContent) throws {
        try install(Self.decode(code), for: game)
    }

    private func install(_ data: Data, for game: VitaContent) throws {
        let file = try destination(for: game)
        try check(data, for: game)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var privateRoot = root
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try privateRoot.setResourceValues(attributes)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
    }

    func removeAttached(for game: VitaContent) throws {
        let url = try destination(for: game)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    // The public zRIF DEFLATE dictionary from mmozeiko/pkg2zip (Unlicense).
    // Its fixed strings are common content-ID prefixes used by the file format.
    static let dictionary: [UInt8] = {
        var bytes = [UInt8](repeating: 0, count: 1024)
        bytes.replaceSubrange(880..<885, with: "00009".utf8)
        bytes.replaceSubrange(896..<911, with: "000060000700008".utf8)
        bytes.replaceSubrange(912..<1008, with: "0000300004000050_00-ADDCONT00002-PCSG00000000001-PCSE000-PCSF000-PCSC000-PCSD000-PCSA000-PCSB000".utf8)
        bytes.replaceSubrange(1008..., with: [0, 1, 0, 1, 0, 1, 0, 2, 0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01])
        return bytes
    }()

    private static func decode(_ code: String) throws -> Data {
        guard code.utf8.count <= 4096,
              let compressed = Data(base64Encoded: code.filter { !$0.isWhitespace }), !compressed.isEmpty else {
            throw VitaLicenseError.invalidCode
        }
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw VitaLicenseError.invalidCode }
        defer { inflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: 513)
        let complete = compressed.withUnsafeBytes { input in
            output.withUnsafeMutableBufferPointer { buffer in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = buffer.baseAddress
                stream.avail_out = uInt(buffer.count)
                var result = inflate(&stream, Z_FINISH)
                if result == Z_NEED_DICT {
                    let set = dictionary.withUnsafeBufferPointer { inflateSetDictionary(&stream, $0.baseAddress, uInt($0.count)) }
                    guard set == Z_OK else { return false }
                    result = inflate(&stream, Z_FINISH)
                }
                return result == Z_STREAM_END && stream.total_out == 512 && stream.avail_in == 0
            }
        }
        guard complete else { throw VitaLicenseError.invalidCode }
        return Data(output.prefix(512))
    }
}
