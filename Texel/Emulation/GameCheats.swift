import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct GameCheat: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var code: String
    var enabled = false

    var displayName: String {
        guard name.contains("&") else { return name }
        return name.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    static func saved(for game: UUID) -> [Self] {
        guard let data = UserDefaults.standard.data(forKey: "cheats." + game.uuidString) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    /// Core-handled libretro codes. RetroArch memory writes use a different interface.
    static func parse(_ text: String, system: GameSystem, discID: String? = nil) -> [Self] {
        if system == .n3ds { return ThreeDSCheats.parse(text) }
        if system == .psp, text.components(separatedBy: .newlines).contains(where: {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("_C0 ") || line.hasPrefix("_C1 ")
        }) { return PSPCheats.parseINI(text, discID: discID) }
        if system.usesDolphinCheats, text.components(separatedBy: .newlines).contains(where: {
            ["[ActionReplay]", "[Gecko]"].contains($0.trimmingCharacters(in: .whitespaces))
        }) { return DolphinCheats.parseINI(text) }
        var entries: [Int: [String:String]] = [:]
        for line in text.components(separatedBy: .newlines) {
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).split(separator: "_", maxSplits: 1)
            guard key.count == 2, key[0].hasPrefix("cheat"), let n = Int(key[0].dropFirst(5)), n >= 0 else { continue }
            entries[n, default: [:]][String(key[1])] = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        if system == .dreamcast { return DreamcastMemoryCheat.imported(entries) }
        return entries.keys.sorted().enumerated().compactMap { ordinal, index in
            guard let row = entries[index], row["handler"] != "1", let code = row["code"],
                  let valid = system.cheatCode(code) else { return nil }
            let description = row["desc"].flatMap { $0.isEmpty ? nil : $0 }
            return Self(name: description ?? String(format: "Cheat %lld".localized, ordinal + 1), code: valid)
        }
    }
}

extension GameSystem {
    var usesDolphinCheats: Bool { self == .gamecube || self == .wii }

    var cheatDirectory: String? {
        switch self {
        case .dreamcast: "Sega - Dreamcast"
        case .gba: "Nintendo - Game Boy Advance"
        case .nds: "Nintendo - Nintendo DS"
        case .n3ds: "Sharkive 3DS"
        case .gb: "Nintendo - Game Boy"
        case .gbc: "Nintendo - Game Boy Color"
        case .gamecube, .wii: "Dolphin GameSettings"
        case .nes: "Nintendo - Nintendo Entertainment System"
        case .snes: "Nintendo - Super Nintendo Entertainment System"
        case .n64: "Nintendo - Nintendo 64"
        case .genesis: "Sega - Mega Drive - Genesis"
        case .ps1: "Sony - PlayStation"
        case .psp: "Sony - PlayStation Portable"
        default: nil
        }
    }

    func cheatCode(_ input: String) -> String? {
        if usesDolphinCheats { return DolphinCheats.canonical(input) }
        if self == .psp { return PSPCheats.canonical(input) }
        if self == .n3ds { return ThreeDSCheats.canonical(input) }
        if self == .dreamcast { return DreamcastMemoryCheat(code: input)?.code }
        var code = input.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "+").uppercased()
        if self == .nds {
            let fields = code.split { $0 == "+" || $0.isWhitespace }
            guard (2...128).contains(fields.count), fields.count.isMultiple(of: 2) else { return nil }
            var words: [UInt32] = []
            for field in fields {
                guard field.utf8.count == 8, field.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }),
                      let word = UInt32(field, radix: 16) else { return nil }
                words.append(word)
            }
            var index = 0
            while index < words.count {
                let op = words[index] >> 24, value = words[index + 1]
                if (0xC0...0xCF).contains(op), ![0xC0, 0xC5, 0xC6].contains(op) { return nil }
                if (0xDD...0xDF).contains(op) { return nil }
                if (op == 0xC0 || op >= 0xF0), value > 65535 { return nil }
                index += 2
                if op >> 4 == 0xE {
                    let rows = Int(value / 8) + (value.isMultiple(of: 8) ? 0 : 1)
                    guard rows <= (words.count - index) / 2 else { return nil }
                    index += rows * 2
                }
            }
            return stride(from: 0, to: fields.count, by: 2)
                .map { "\(fields[$0]) \(fields[$0 + 1])" }.joined(separator: "+")
        }
        guard (6...1024).contains(code.utf8.count), cheatDirectory != nil else { return nil }
        let group: String
        switch self {
        case .nes: group = #"(?:[APZLGITYEOXUKSVN]{6}|[APZLGITYEOXUKSVN]{8}|[0-9A-F]{8}|[0-9A-F]{4}(?:\?[0-9A-F]{2})?:[0-9A-F]{2})"#
        case .snes: group = #"(?:[0-9A-F]{4}-[0-9A-F]{4}|[0-9A-F]{8})"#
        case .genesis:
            code = code.replacingOccurrences(of: #"([0-9A-F]{6})[- ]([0-9A-F]{4})(?=\+|$)"#, with: "$1:$2", options: .regularExpression)
            group = #"(?:[0-9A-HJKMNPRSTVWXYZ]{4}-[0-9A-HJKMNPRSTVWXYZ]{4}|[0-9A-F]{6}:[0-9A-F]{4})"#
        case .gb, .gbc: group = #"(?:[0-9A-F]{8}|[0-9A-F]{3}-[0-9A-F]{3}(?:-[0-9A-F]{3})?)"#
        case .gba:
            // mGBA consumes a space between address and value, including for compact CodeBreaker input.
            code = code.replacingOccurrences(of: #"([0-9A-F]{8})[ +]?([0-9A-F]{8}|[0-9A-F]{4})(?=\+|$)"#, with: "$1 $2", options: .regularExpression)
            group = #"[0-9A-F]{8} (?:[0-9A-F]{8}|[0-9A-F]{4})"#
        case .ps1, .n64: group = #"[0-9A-F]{8}[ +][0-9A-F]{4}"#
        default: return nil
        }
        return code.range(of: "^" + group + "(?:\\+" + group + ")*$", options: .regularExpression) != nil ? code : nil
    }
}

/// File names are public catalog metadata. Keep yesterday's index usable during a service outage.
actor CheatFileIndex {
    private let folder: URL
    private var loading: [String: Task<[String], Error>] = [:]

    init(folder: URL) { self.folder = folder }

    func names(in directory: String, now: Date = .now, fetch: @escaping @Sendable () async throws -> [String]) async throws -> [String] {
        // Directory names come from GameSystem. Encode separators so each console occupies one file.
        let file = folder.appendingPathComponent(Data(directory.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_") + ".plist")
        let stored = (try? Data(contentsOf: file)).flatMap { try? PropertyListDecoder().decode(Entry.self, from: $0) }
        if let stored, (0..<86_400).contains(now.timeIntervalSince(stored.updated)) { return stored.names }
        if let pending = loading[directory] { return try await pending.value }
        let task = Task {
            do {
                let names = try await fetch()
                if let bytes = try? PropertyListEncoder().encode(Entry(updated: now, names: names)) {
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try? bytes.write(to: file, options: .atomic)
                }
                return names
            } catch {
                if let stored { return stored.names }
                throw error
            }
        }
        loading[directory] = task
        defer { loading.removeValue(forKey: directory) }
        return try await task.value
    }

    private struct Entry: Codable { let updated: Date; let names: [String] }
}

enum CheatCatalog {
    struct Entry: Decodable { let path: String; let sha: String }
    struct Tree: Decodable { let tree: [Entry] }
    static let repo = URL(string: "https://api.github.com/repos/libretro/libretro-database")!
    private static let index = CheatFileIndex(folder: URL.cachesDirectory.appendingPathComponent("CheatCatalog", isDirectory: true))

    private static func words(_ value: String) -> [String] {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private struct Release {
        let title: [String]
        var regions = Set<String>()
        var languages = Set<String>()
        var editions = Set<String>()

        init(_ name: String) {
            let parts = name.components(separatedBy: " (")
            title = words(parts[0])
            for part in parts.dropFirst() {
                let tag = part.trimmingCharacters(in: CharacterSet(charactersIn: ") "))
                let entries = tag.lowercased().components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let regionNames = entries.compactMap { Self.regionNames[$0] }
                if regionNames.count == entries.count {
                    regions.formUnion(regionNames)
                } else if entries.allSatisfy(Self.languageCodes.contains) {
                    languages.formUnion(entries)
                } else if !Self.codeFormats.contains(tag.lowercased()) {
                    editions.insert(words(tag).joined(separator: " "))
                }
            }
        }

        private static let regionNames = Dictionary(uniqueKeysWithValues:
            ["usa", "europe", "japan", "australia", "canada", "germany", "france", "italy", "spain",
             "korea", "china", "taiwan", "brazil", "netherlands", "sweden", "uk", "asia", "world"]
                .map { ($0, $0) }).merging(["u": "usa", "us": "usa", "e": "europe", "j": "japan"]) { first, _ in first }
        private static let languageCodes: Set<String> = ["en", "fr", "de", "es", "it", "ja", "ko", "zh", "nl", "pt", "sv", "da", "no", "fi", "pl", "ru"]
        private static let codeFormats: Set<String> = ["game genie", "game shark", "gameshark", "action replay", "pro action replay", "code breaker", "codebreaker", "game buster", "retroarch"]

        func sharesRelease(with other: Release) -> Bool {
            title == other.title && editions == other.editions && !regions.isDisjoint(with: other.regions)
                && (languages.isEmpty || other.languages.isEmpty || !languages.isDisjoint(with: other.languages))
        }
    }

    /// Catalogs can omit languages and list just one market of a multi-region release.
    static func matches(in catalog: [String], query: String, identified: String?) -> [String] {
        let terms = words(query)
        guard !terms.isEmpty else { return [] }
        let exact = identified.map(words) ?? []
        let release = identified.map(Release.init)
        return catalog.compactMap { path -> (String, Int)? in
            let file = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let tokens = words(file)
            guard terms.allSatisfy({ term in tokens.contains(where: { $0.hasPrefix(term) }) }) else { return nil }
            let rank: Int
            if tokens == exact { rank = 0 }
            else if let release, release.sharesRelease(with: Release(file)) { rank = 1 }
            else if tokens.starts(with: terms) { rank = 2 }
            else { rank = 3 }
            return (path, rank)
        }.sorted { $0.1 == $1.1 ? $0.0.localizedStandardCompare($1.0) == .orderedAscending : $0.1 < $1.1 }.map(\.0)
    }
    /// The one file that is this exact release, when the game was identified by its contents: same name, or the same
    /// title, edition and region. Nil when there are none or several, so the player chooses.
    static func automaticMatch(in catalog: [String], identified: String?) -> String? {
        guard let identified else { return nil }
        let exact = words(identified)
        let release = Release(identified)
        let files = catalog.map { ($0, URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent) }
        let same = files.filter { words($0.1) == exact }
        if same.count == 1 { return same[0].0 }
        let equivalent = files.filter { release.sharesRelease(with: Release($0.1)) }
        return equivalent.count == 1 ? equivalent[0].0 : nil
    }

    static func data(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let limited = http.statusCode == 429 || (http.statusCode == 403 && http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0")
            let detail = limited ? "The cheat catalog has reached its request limit. Try again later.".localized
                : String(format: "The cheat catalog returned HTTP %lld.".localized, http.statusCode)
            throw NSError(domain: "CheatCatalog", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: detail])
        }
        guard response is HTTPURLResponse, data.count <= 12_000_000 else { throw URLError(.badServerResponse) }
        return data
    }

    static func names(in directory: String) async throws -> [String] {
        try await index.names(in: directory) { try await fetchNames(in: directory) }
    }

    private static func fetchNames(in directory: String) async throws -> [String] {
        let root = try JSONDecoder().decode([Entry].self, from: await data(repo.appendingPathComponent("contents/cht")))
        guard let sha = root.first(where: { $0.path == "cht/" + directory })?.sha else { return [] }
        let url = repo.appendingPathComponent("git/trees/" + sha).appending(queryItems: [URLQueryItem(name: "recursive", value: "1")])
        return try JSONDecoder().decode(Tree.self, from: await data(url)).tree.map(\.path).filter { $0.hasSuffix(".cht") }
    }

    static func cheats(directory: String, name: String, system: GameSystem) async throws -> [GameCheat] {
        let base = URL(string: "https://raw.githubusercontent.com/libretro/libretro-database/master/cht")!
        let bytes = try await data(base.appendingPathComponent(directory).appendingPathComponent(name))
        return GameCheat.parse(String(decoding: bytes, as: UTF8.self), system: system)
    }
}

@Observable
final class GameCheatNavigation {
    enum Row: Hashable {
        case saved(UUID), find, file(String), more

        var accessibilityIdentifier: String {
            switch self {
            case .saved(let id): "cheats.saved." + id.uuidString
            case .find: "cheats.find"
            case .file(let name): "cheats.file." + name
            case .more: "cheats.more"
            }
        }
    }

    enum Request: Equatable { case catalog, file(String) }

    var selection: Row = .find
    var request: Request?

    func isEnabled(_ row: Row) -> Bool {
        switch row {
        case .find, .file: request == nil
        case .saved, .more: true
        }
    }

    var enabledSelectionIdentifier: String? {
        isEnabled(selection) ? selection.accessibilityIdentifier : nil
    }
}

struct GameCheatsView: View {
    let game: Game
    let rom: URL
    let session: EmulatorSession
    @Environment(\.dismiss) private var dismiss
    @Environment(ControllerManager.self) private var pad
    private typealias Row = GameCheatNavigation.Row
    @Environment(GameCheatNavigation.self) private var providedNavigation: GameCheatNavigation?
    @State private var localNavigation = GameCheatNavigation()
    private var navigation: GameCheatNavigation { providedNavigation ?? localNavigation }
    private enum Field { case name, code, query }
    @FocusState private var editing: Field?
    @State private var usingPad = false
    @State private var selectImported = false
    @State private var fileLimit = 40
    @State private var cheats: [GameCheat] = []
    @State private var name = ""
    @State private var code = ""
    @State private var query = ""
    @State private var catalog: [String] = []
    @State private var importing = false
    @State private var identified: String?
    @State private var matches: [String] = []
    @State private var message = ""
    /// The lookup the screen starts by itself when it opens: it loads the game's own file when there's exactly one.
    @State private var automatic = false
    @State private var autoLoaded: String?

    init(game: Game, rom: URL, session: EmulatorSession) {
        self.game = game
        self.rom = rom
        self.session = session
        _cheats = State(initialValue: GameCheat.saved(for: game.id))
        _query = State(initialValue: game.title)
        if game.system == .n3ds, let id = session.threeDSCheatTitleID {
            _identified = State(initialValue: String(format: "%016llX", id))
        } else if game.system.usesDolphinCheats {
            if let disc = session.dolphinCheatDisc {
                _identified = State(initialValue: "\(disc.id) · Revision \(disc.revision)")
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                cheatList
                    .onChange(of: navigation.selection) { _, row in
                        guard usingPad, editing == nil, !importing else { return }
                        switch row {
                        case .saved(let id): scroll.scrollTo(id, anchor: .center)
                        case .file(let name): scroll.scrollTo(name, anchor: .center)
                        case .find, .more: scroll.scrollTo(row, anchor: .center)
                        }
                    }
            }
            .navigationTitle("Cheats")
            .toolbar { Button("Done") { dismiss() } }
            .task(id: navigation.request) {
                guard let request = navigation.request, let directory = game.system.cheatDirectory else { return }
                defer { if !Task.isCancelled { selectImported = false; self.navigation.request = nil } }
                do {
                    switch request {
                    case .catalog:
                        if game.system == .n3ds {
                            guard let titleID = session.threeDSCheatTitleID else {
                                message = "This game has no 3DS title ID. You can import or create codes."
                                return
                            }
                            identified = String(format: "%016llX", titleID)
                            let entries = try await ThreeDSCheats.online(titleID: titleID)
                            try Task.checkCancellation()
                            if entries.isEmpty { message = "No supported Sharkive codes for this title ID." }
                            else { merge(entries); if automatic { foundAutomatically(entries.count) } }
                            return
                        }
                        if game.system.usesDolphinCheats {
                            guard let disc = session.dolphinCheatDisc else {
                                message = "This game has no disc ID for an online lookup."
                                return
                            }
                            identified = "\(disc.id) · Revision \(disc.revision)"
                            let entries = try await DolphinCheats.online(for: disc)
                            try Task.checkCancellation()
                            if entries.isEmpty { message = "No supported direct writes were found for this disc and revision." }
                            else { merge(entries); if automatic { foundAutomatically(entries.count) } }
                            return
                        }
                        let extras = await Task.detached(priority: .utility) { (try? DiscFiles.companions(of: rom)) ?? [] }.value
                        try Task.checkCancellation()
                        if game.system == .psp, let disc = GameIdentifier.serial(primary: rom, extras: extras, system: .psp) {
                            identified = disc
                            let files = try await CheatCatalog.names(in: directory)
                            try Task.checkCancellation()
                            let exact = PSPCheats.matches(files, discID: disc)
                            query = ""
                            catalog = exact
                            matches = exact
                            message = exact.isEmpty ? "No online cheats matched this PSP disc." : "Choose a file for this PSP disc."
                            if automatic, exact.count == 1 { loadAutomatically(exact[0]) }
                            return
                        }
                        let known = await GameIdentifier.shared.identify(primary: rom, extras: extras, system: game.system)
                        try Task.checkCancellation()
                        identified = known
                        if let known, query == game.title { query = String(known.components(separatedBy: " (")[0]) }
                        let files = try await CheatCatalog.names(in: directory)
                        try Task.checkCancellation()
                        catalog = files
                        updateMatches()
                        if automatic, let file = CheatCatalog.automaticMatch(in: files, identified: known) { loadAutomatically(file) }
                    case .file(let file):
                        let items = try await CheatCatalog.cheats(directory: directory, name: file, system: game.system)
                        try Task.checkCancellation()
                        merge(items)
                        if autoLoaded == file, !items.isEmpty {
                            message = String(format: "Found %lld cheats for this game automatically (%@). Turn on the ones you want to use.".localized,
                                             items.count, file.replacingOccurrences(of: ".cht", with: ""))
                        }
                    }
                } catch { if !Task.isCancelled { message = error.localizedDescription } }
            }
            .onChange(of: query) { updateMatches() }
            .onChange(of: cheats) { previous, current in
                let active = current.filter(\.enabled)
                let tooManyPSPRows = game.system == .psp && active.reduce(0) { $0 + (PSPCheats.words($1.code)?.count ?? 0) / 2 } > PSPCheats.maximumRows
                if (game.system == .dreamcast && active.count > DreamcastMemoryCheat.maximumActive) ||
                    (game.system == .n3ds && active.count > ThreeDSCheats.maximumActive) || tooManyPSPRows {
                    cheats = previous
                    message = "Turn off another cheat before enabling more."
                    return
                }
                UserDefaults.standard.set(try? JSONEncoder().encode(current), forKey: "cheats." + game.id.uuidString)
                if previous.filter(\.enabled) != current.filter(\.enabled) { session.applyCheats(current) }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 2_000_000 else { throw CocoaError(.fileReadTooLarge) }
                    if game.system == .n3ds, !ThreeDSCheats.matchesFile(url, titleID: session.threeDSCheatTitleID) {
                        message = "This cheat file’s title ID doesn’t match the running game."
                        return
                    }
                    let disc = game.system == .psp ? GameIdentifier.serial(primary: rom, extras: [], system: .psp) : nil
                    merge(GameCheat.parse(try String(contentsOf: url, encoding: .utf8), system: game.system, discID: disc))
                } catch { message = error.localizedDescription }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if pad.isConnected, editing == nil, !importing {
                HStack(spacing: 12) {
                    Label("Select", systemImage: pad.confirmSymbol)
                    Label("Back", systemImage: pad.backSymbol)
                    Text("←→ Page")
                    Text("L/R Sections")
                }
                .font(.caption).frame(maxWidth: .infinity).padding(6).background(.bar)
            }
        }
        .onAppear {
            // Every console with an online catalog looks the game up when the screen opens; with nothing saved yet, the
            // game's own file loads by itself.
            // 3DS and GameCube/Wii codes come straight from the title or disc ID, so they're fetched only while the list is
            // empty (a code the player deleted doesn't come back).
            let direct = game.system.usesDolphinCheats || game.system == .n3ds
            if game.system.cheatDirectory != nil, !direct || cheats.isEmpty {
                automatic = cheats.isEmpty
                navigation.request = .catalog
            }
            usingPad = pad.isConnected
            navigation.selection = cheats.first.map { .saved($0.id) } ?? .find
            pad.push("game-cheats", capturesMenu: true, handle)
        }
        .onDisappear {
            navigation.request = nil
            pad.pop("game-cheats")
            pad.editingNativeInput = false
        }
        .onChange(of: editing != nil || importing) { _, isEditing in
            pad.editingNativeInput = isEditing
            if isEditing { usingPad = false }
        }
        .onChange(of: cheats.count) { _, _ in
            if case .saved(let id) = navigation.selection, !cheats.contains(where: { $0.id == id }) {
                navigation.selection = cheats.first.map { .saved($0.id) } ?? .find
            }
        }
        .onChange(of: matches.first) { _, first in
            if usingPad, editing == nil, !importing, navigation.selection == .find, cheats.isEmpty, let first {
                navigation.selection = .file(first)
            }
        }
    }

    private var importTitle: String {
        switch game.system {
        case .n3ds: "Import Gateway .txt"
        case .gamecube, .wii: "Import .cht or Dolphin .ini"
        case .psp: "Import .cht or CWCheat .ini"
        default: "Import .cht file"
        }
    }

    private var cheatList: some View {
        List {
            Section(game.title) {
                ForEach($cheats) { $cheat in
                    Toggle(cheat.displayName, isOn: $cheat.enabled)
                        .listRowBackground(rowBackground(.saved(cheat.id)))
                        .accessibilityIdentifier(Row.saved(cheat.id).accessibilityIdentifier)
                }
                .onDelete { cheats.remove(atOffsets: $0) }
                Button(importTitle.localized) { importing = true }
                    .accessibilityIdentifier("cheats.import")
            }
            Section("Create a cheat") {
                if game.system == .n3ds {
                    Text("Enter a Gateway direct write as two eight-digit hex words per line. Base address and reset lines are supported. Choose codes for your game’s update version.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if game.system == .psp {
                    Text("Enter a CWCheat direct write as two eight-digit hex words per line. You can paste _L lines from a PSP cheat file.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if game.system.usesDolphinCheats {
                    Text("Enter a direct MEM1 write as two eight-digit hex words per line. Turning a code off stops further writes. Some changes last until the game resets.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if game.system == .dreamcast {
                    Text("Enter a RAM offset and a value in hex, such as 001000:00FF. Use 2, 4 or 8 value digits for an 8-, 16- or 32-bit little-endian write.")
                        .font(.caption)
                }
                TextField("Name", text: $name).focused($editing, equals: .name)
                TextField("Code", text: $code, axis: .vertical).autocorrectionDisabled().textInputAutocapitalization(.characters)
                    .focused($editing, equals: .code)
                Button("Add code") {
                    guard let value = game.system.cheatCode(code) else { message = "Check the code format for this console."; return }
                    merge([GameCheat(name: name, code: value)])
                    code = ""; name = ""
                }.disabled(name.isEmpty || code.isEmpty)
            }
            Section("Online cheats") {
                if !game.system.usesDolphinCheats && game.system != .n3ds { TextField("Game title or region", text: $query).focused($editing, equals: .query) }
                Button("Find cheats for this game") { navigation.request = .catalog }
                    .disabled(!navigation.isEnabled(.find))
                    .accessibilityIdentifier(Row.find.accessibilityIdentifier)
                    .id(Row.find)
                    .listRowBackground(rowBackground(.find))
                if navigation.request != nil { ProgressView() }
                if let identified { Text("Identified as \(identified.replacingOccurrences(of: " · Revision ", with: " · " + "Revision".localized + " "))").font(.caption) }
                ForEach(matches.prefix(fileLimit), id: \.self) { file in
                    Button(file.replacingOccurrences(of: ".cht", with: "")) { navigation.request = .file(file) }
                        .disabled(!navigation.isEnabled(.file(file)))
                        .accessibilityIdentifier(Row.file(file).accessibilityIdentifier)
                        .listRowBackground(rowBackground(.file(file)))
                }
                if fileLimit < matches.count {
                    Button("Show more matching files") { showMore() }
                        .id(Row.more)
                        .accessibilityIdentifier(Row.more.accessibilityIdentifier)
                        .listRowBackground(rowBackground(.more))
                }
                if game.system.usesDolphinCheats {
                    Link("Dolphin game settings", destination: DolphinCheats.upstream)
                } else if game.system == .n3ds {
                    Link("Sharkive · 3DS Gateway cheats", destination: ThreeDSCheats.upstream)
                } else {
                    Link("Libretro cheat database · CC BY-SA 4.0", destination: URL(string:"https://github.com/libretro/libretro-database")!)
                }
            }
            if !message.isEmpty { Text(message.localized).foregroundStyle(.secondary) }
        }
    }

    private func rowBackground(_ row: Row) -> Color? {
        pad.isConnected && usingPad && navigation.selection == row ? Theme.v.opacity(0.25) : nil
    }

    private var rows: [Row] {
        cheats.map { .saved($0.id) } + [.find] + matches.prefix(fileLimit).map(Row.file)
            + (fileLimit < matches.count ? [.more] : [])
    }

    private func handle(_ command: PadCommand) {
        guard editing == nil, !importing else { return }
        usingPad = true
        switch command {
        case .up: moveSelection(by: -1)
        case .down: moveSelection(by: 1)
        case .left: moveSelection(by: -10)
        case .right: moveSelection(by: 10)
        case .previousTab: navigation.selection = cheats.first.map { .saved($0.id) } ?? .find
        case .nextTab: navigation.selection = matches.first.map(Row.file) ?? .find
        case .confirm:
            guard navigation.isEnabled(navigation.selection) else { return }
            switch navigation.selection {
            case .saved(let id):
                if let index = cheats.firstIndex(where: { $0.id == id }) { cheats[index].enabled.toggle() }
            case .find:
                selectImported = game.system.usesDolphinCheats || game.system == .n3ds
                navigation.request = .catalog
            case .file(let file):
                selectImported = true
                navigation.request = .file(file)
            case .more: showMore()
            }
        case .back: dismiss()
        default: break
        }
    }

    private func moveSelection(by step: Int) {
        let choices = rows
        let index = choices.firstIndex(of: navigation.selection) ?? 0
        navigation.selection = choices[min(max(0, index + step), choices.count - 1)]
    }

    private func showMore() {
        let start = fileLimit
        fileLimit += 40
        if usingPad, matches.indices.contains(start) { navigation.selection = .file(matches[start]) }
    }

    private func updateMatches() {
        matches = game.system == .psp && query.isEmpty ? catalog : CheatCatalog.matches(in: catalog, query: query, identified: identified)
        fileLimit = 40
        if case .file(let file) = navigation.selection, !matches.prefix(fileLimit).contains(file) { navigation.selection = .find }
        if navigation.selection == .more { navigation.selection = .find }
        if !catalog.isEmpty {
            message = matches.isEmpty ? "No matching file. Try a shorter title." : "Choose a file matching your game’s region and revision."
        }
    }

    private func foundAutomatically(_ count: Int) {
        automatic = false
        message = String(format: "Found %lld cheats for this game automatically. Turn on the ones you want to use.".localized, count)
    }

    private func loadAutomatically(_ file: String) {
        automatic = false
        autoLoaded = file
        Task { @MainActor in
            // The catalog request has to finish first; the file request then runs through the same task.
            while navigation.request != nil { try? await Task.sleep(for: .milliseconds(50)) }
            navigation.request = .file(file)
        }
    }

    private func merge(_ items: [GameCheat]) {
        func key(_ item: GameCheat) -> String {
            // Dreamcast aliases and 3DS revision labels can describe the same memory writes.
            [.dreamcast, .n3ds].contains(game.system) ? item.code + "\n" + item.name : item.code
        }
        var known = Set(cheats.map(key))
        let added = items.filter { known.insert(key($0)).inserted }
        cheats += added
        if selectImported {
            let first = added.first ?? items.first.flatMap { item in cheats.first { key($0) == key(item) } }
            if let first { navigation.selection = .saved(first.id) }
            selectImported = false
        }
        message = items.isEmpty ? (game.system == .dreamcast ? "No supported constant RAM writes. Files with conditional cheats aren’t supported." : "No supported core codes found in this file.") : String(format: "Added %lld cheats. Turn on the ones you want to use.".localized, added.count)
    }
}
