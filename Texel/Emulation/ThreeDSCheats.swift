import Foundation

/// The subset of Gateway codes supported by our Azahar adapter. Parse a whole entry atomically:
/// dropping an unsupported guard from a multi-line code would turn it into an unconditional write.
enum ThreeDSCheats {
    static let upstream = URL(string: "https://github.com/FlagBrew/Sharkive")!
    static let maximumActive = 64
    // Azahar's process image, heap, linear heap and New 3DS linear heap.
    private static let ramRanges: [Range<UInt64>] = [
        0x00100000..<0x04000000, 0x08000000..<0x10000000,
        0x14000000..<0x1C000000, 0x30000000..<0x40000000
    ]

    static func canonical(_ input: String) -> String? {
        var base: UInt64 = 0
        var result: [String] = []
        var hasWrite = false
        for raw in input.split(whereSeparator: \.isNewline) {
            let fields = raw.split(whereSeparator: \.isWhitespace)
            guard !fields.isEmpty else { continue }
            guard result.count < 128, fields.count == 2,
                  fields.allSatisfy({ $0.utf8.count == 8 && $0.allSatisfy(\.isHexDigit) }),
                  let left = UInt32(fields[0], radix: 16), let right = UInt32(fields[1], radix: 16) else { return nil }
            switch left {
            case 0xD3000000: base = UInt64(right)
            case 0xD2000000 where right == 0: base = 0
            default:
                let type = left >> 28
                guard type <= 2 else { return nil }
                let width = UInt64(4 >> type)
                let address = base + UInt64(left & 0x0FFFFFFF)
                guard ramRanges.contains(where: { $0.contains(address) && $0.contains(address + width - 1) }),
                      address % width == 0,
                      type != 1 || right <= 0xFFFF, type != 2 || right <= 0xFF else { return nil }
                hasWrite = true
            }
            result.append(String(format: "%08X %08X", left, right))
        }
        return hasWrite ? result.joined(separator: "\n") : nil
    }

    static func parse(_ text: String) -> [GameCheat] {
        var result: [GameCheat] = []
        var name: String?
        var lines: [String] = []
        func finish() {
            if let name, !name.isEmpty, let code = canonical(lines.joined(separator: "\n")) {
                result.append(GameCheat(name: name, code: code))
            }
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("["), line.hasSuffix("]") {
                finish()
                name = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                lines.removeAll(keepingCapacity: true)
            } else if name != nil, !line.isEmpty, !line.hasPrefix("*") {
                lines.append(line)
            }
        }
        finish()
        return result
    }

    static func matchesFile(_ url: URL, titleID: UInt64?) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent
        guard stem.count == 16, stem.allSatisfy(\.isHexDigit), let namedID = UInt64(stem, radix: 16) else { return true }
        return titleID == namedID
    }

    static func catalogURL(titleID: UInt64) -> URL? {
        guard titleID != 0 else { return nil }
        return URL(string: "https://raw.githubusercontent.com/FlagBrew/Sharkive/master/3ds/")?
            .appendingPathComponent(String(format: "%016llX.txt", titleID))
    }

    static func online(titleID: UInt64) async throws -> [GameCheat] {
        guard let url = catalogURL(titleID: titleID) else { return [] }
        do {
            let data = try await CheatCatalog.data(url)
            return parse(String(decoding: data, as: UTF8.self))
        } catch let error as NSError where error.domain == "CheatCatalog" && error.code == 404 {
            return []
        }
    }
}
