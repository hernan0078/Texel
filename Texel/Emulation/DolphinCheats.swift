import Foundation

/// Action Replay and Gecko share these unencrypted, single-address MEM1 writes.
enum DolphinCheats {
    struct Disc: Equatable {
        let id: String
        let revision: UInt16

        init?(id: String, revision: UInt16) {
            guard id.utf8.count == 6, id.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else { return nil }
            self.id = id
            self.revision = revision
        }

        var settingsNames: [String] { [String(id.prefix(1)), String(id.prefix(3)), id, "\(id)r\(revision)"] }
    }

    static let upstream = URL(string: "https://github.com/libretro/dolphin/tree/0863ee3700978e826b0d95b72d4742e537a7325b/Data/Sys/GameSettings")!
    private static let raw = URL(string: "https://raw.githubusercontent.com/libretro/dolphin/0863ee3700978e826b0d95b72d4742e537a7325b/Data/Sys/GameSettings")!

    static func words(_ input: String) -> [UInt32]? {
        let fields = input.split { $0.isWhitespace || $0 == "+" }
        guard (2...128).contains(fields.count), fields.count.isMultiple(of: 2) else { return nil }
        var words: [UInt32] = []
        for field in fields {
            guard field.utf8.count == 8, field.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }), let word = UInt32(field, radix: 16) else { return nil }
            words.append(word)
        }
        for index in stride(from: 0, to: words.count, by: 2) {
            let command = words[index], value = words[index + 1]
            let type = command >> 25, offset = command & 0x01ff_ffff
            guard type <= 2 else { return nil }
            let width: UInt32 = 1 << type
            guard offset <= 0x0180_0000 - width, offset.isMultiple(of: width),
                  type != 0 || (offset != 0 && value <= 0xff), type != 1 || value <= 0xffff else { return nil }
        }
        return words
    }

    static func canonical(_ input: String) -> String? {
        guard let words = words(input) else { return nil }
        return stride(from: 0, to: words.count, by: 2)
            .map { String(format: "%08X %08X", words[$0], words[$0 + 1]) }.joined(separator: "+")
    }

    static func parseINI(_ text: String) -> [GameCheat] {
        var entries: [GameCheat] = [], name: String?, rows: [String] = []
        var codesSection = false
        func finish() {
            if let name, let code = canonical(rows.joined(separator: "+")) {
                entries.append(GameCheat(name: name, code: code))
            }
            name = nil
            rows.removeAll(keepingCapacity: true)
        }
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                finish()
                codesSection = line == "[ActionReplay]" || line == "[Gecko]"
            } else if codesSection, line.hasPrefix("$") {
                finish()
                let title = line.dropFirst().trimmingCharacters(in: .whitespaces)
                name = title.isEmpty ? nil : title
            } else if codesSection, name != nil, !line.isEmpty, !line.hasPrefix("*"), !line.hasPrefix("#"), !line.hasPrefix(";") {
                rows.append(line)
            }
        }
        finish()
        return entries
    }

    static func online(for disc: Disc) async throws -> [GameCheat] {
        var entries: [GameCheat] = []
        for name in disc.settingsNames {
            try Task.checkCancellation()
            let (data, response) = try await URLSession.shared.data(from: raw.appendingPathComponent(name + ".ini"))
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 404 { continue }
            guard http.statusCode == 200, data.count <= 2_000_000 else { throw URLError(.badServerResponse) }
            entries += parseINI(String(decoding: data, as: UTF8.self))
        }
        // A more specific INI can refine a same-named code in a shared regional file.
        var seen = Set<String>()
        return entries.reversed().filter { seen.insert($0.name).inserted }.reversed()
    }
}
