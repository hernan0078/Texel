import Foundation

/// PPSSPP CWCheat direct writes to the PSP's user RAM.
enum PSPCheats {
    static let maximumRows = 4096

    static func words(_ text: String) -> [UInt32]? {
        let fields = text.uppercased().split { $0.isWhitespace || $0 == "+" }
        guard !fields.isEmpty, fields.count <= 192 else { return nil }
        var words: [UInt32] = []
        var index = 0
        while index < fields.count {
            if fields[index] == "_L" { index += 1 }
            guard index + 1 < fields.count else { return nil }
            for token in fields[index...index + 1] {
                let hex = token.hasPrefix("0X") ? token.dropFirst(2) : token
                guard hex.utf8.count == 8, hex.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }),
                      let word = UInt32(hex, radix: 16) else { return nil }
                words.append(word)
            }
            let op = words[words.count - 2], value = words[words.count - 1]
            let type = op >> 28, offset = op & 0x0fff_ffff
            guard type <= 2, op != 0 || value != 0, type != 1 || value <= 0xffff else { return nil }
            let width: UInt32 = type == 0 ? (value > 0xffff ? 4 : value > 0xff ? 2 : 1) : 1 << type
            guard offset <= 0x0380_0000 - width, offset.isMultiple(of: width) else { return nil }
            index += 2
        }
        return words
    }

    static func canonical(_ text: String) -> String? {
        guard let words = words(text) else { return nil }
        return stride(from: 0, to: words.count, by: 2).map {
            String(format: "%08X %08X", words[$0], words[$0 + 1])
        }.joined(separator: "+")
    }

    static func matches(_ files: [String], discID: String) -> [String] {
        let id = GameIdentifier.normalizedSerial(discID)
        guard id.count == 9 else { return [] }
        return files.filter { file in
            let name = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
            guard name.hasSuffix("]"), let bracket = name.lastIndex(of: "[") else { return false }
            return GameIdentifier.normalizedSerial(String(name[bracket...])) == id
        }
    }

    static func parseINI(_ text: String, discID: String?) -> [GameCheat] {
        let lines = text.components(separatedBy: .newlines).map {
            $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{feff}")))
        }
        let ids = Set(lines.filter { $0.hasPrefix("_S ") }.map { GameIdentifier.normalizedSerial(String($0.dropFirst(3))) })
        let target = discID.map(GameIdentifier.normalizedSerial)
        guard ids.count <= 1 || target != nil else { return [] }
        var entries: [GameCheat] = [], name: String?, rows: [String] = []
        var inGame = ids.isEmpty
        func finish() {
            if inGame, let name, !name.isEmpty, let code = canonical(rows.joined(separator: "\n")) {
                entries.append(GameCheat(name: name, code: code))
            }
            name = nil
            rows.removeAll(keepingCapacity: true)
        }
        for line in lines {
            if line.hasPrefix("_S ") {
                finish()
                inGame = target == nil || GameIdentifier.normalizedSerial(String(line.dropFirst(3))) == target
            } else if line.hasPrefix("_C0 ") || line.hasPrefix("_C1 ") {
                finish()
                name = String(line.dropFirst(4))
            } else if name != nil, !line.isEmpty, !line.hasPrefix("//"), !line.hasPrefix("#") {
                rows.append(line)
            }
        }
        finish()
        return entries
    }
}
