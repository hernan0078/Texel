import Foundation

/// A constant write to the Dreamcast's 16 MiB of SH-4 main RAM.
/// The text uses a hexadecimal RAM offset and a little-endian 8-, 16- or 32-bit value.
struct DreamcastMemoryCheat: Equatable {
    static let maximumActive = 256
    private static let ramSize: UInt32 = 16 * 1024 * 1024
    let offset: UInt32
    let width: UInt32
    let value: UInt32

    var code: String { String(format: "%06X:%0*X", offset, Int32(width * 2), value) }

    private init?(offset: UInt32, width: UInt32, value: UInt32) {
        guard [1, 2, 4].contains(width), offset <= Self.ramSize - width,
              width == 4 || value < (1 << (width * 8)) else { return nil }
        self.offset = offset
        self.width = width
        self.value = value
    }

    init?(code: String) {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...8).contains(parts[0].utf8.count), [2, 4, 8].contains(parts[1].utf8.count),
              let offset = UInt32(parts[0], radix: 16), let value = UInt32(parts[1], radix: 16),
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) } }) else { return nil }
        self.init(offset: offset, width: UInt32(parts[1].utf8.count / 2), value: value)
    }

    /// RetroArch CHT numbers use strtoul with base 0.
    private static func number(_ raw: String?) -> UInt32? {
        guard let raw, !raw.isEmpty, raw.first != "+", raw.first != "-" else { return nil }
        if raw.lowercased().hasPrefix("0x") { return UInt32(raw.dropFirst(2), radix: 16) }
        return UInt32(raw, radix: raw.count > 1 && raw.first == "0" ? 8 : 10)
    }

    static func imported(_ entries: [Int: [String: String]]) -> [GameCheat] {
        // A conditional controls the next enabled entry, which may be unrelated in file order.
        // Importing its target as an independent write could silently change the author’s meaning.
        if entries.values.contains(where: { $0["handler"] == "1" && (4...7).contains(number($0["cheat_type"]) ?? 0) }) { return [] }
        return entries.keys.sorted().enumerated().compactMap { ordinal, index in
            guard let row = entries[index], row["handler"] == "1", number(row["cheat_type"]) == 1,
                  number(row["repeat_count"] ?? "1") == 1, number(row["rumble_type"] ?? "0") == 0,
                  let size = number(row["memory_search_size"]), (3...5).contains(size),
                  let address = number(row["address"]), let value = number(row["value"]) else { return nil }
            let width: UInt32 = 1 << (size - 3)
            guard let original = Self(offset: address, width: width, value: value) else { return nil }
            let endian = (row["big_endian"] ?? "false").lowercased()
            let converted: UInt32
            switch endian {
            case "false", "0": converted = value
            case "true", "1":
                switch width {
                case 2: converted = UInt32(UInt16(value).byteSwapped)
                case 4: converted = value.byteSwapped
                default: converted = value
                }
            default: return nil
            }
            guard let cheat = Self(offset: original.offset, width: width, value: converted) else { return nil }
            let name = row["desc"].flatMap { $0.isEmpty ? nil : $0 } ?? String(format: "Cheat %lld".localized, ordinal + 1)
            return GameCheat(name: name, code: cheat.code)
        }
    }

    static func install(_ cheats: [GameCheat], in core: LibretroCore) {
        guard let install = core.setDreamcastRAMCheats else { return }
        var triples: [UInt32] = []
        for item in cheats where item.enabled {
            guard triples.count < maximumActive * 3, let write = Self(code: item.code) else { continue }
            triples.append(contentsOf: [write.offset, write.width, write.value])
        }
        triples.withUnsafeBufferPointer { install($0.baseAddress, UInt32($0.count / 3)) }
    }
}
