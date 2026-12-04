import CommonCrypto
import SwiftUI
import UniformTypeIdentifiers
import ZIPFoundation

/// A file a core can use that Texel can't ship: keys, BIOS and firmware, each dumped from the player's own console.
/// Every console runs most games without them (see `need`); these unlock encrypted games or a more compatible core.
enum SystemFile: String, CaseIterable, Identifiable {
    case switchKeys, switchTitleKeys, switchFirmware, wiiuKeys, ps2BIOS, n3dsKeys, n3dsSeeds, dsBIOS, ps1BIOS, gbaBIOS, vitaKeys

    var id: String { rawValue }

    var system: GameSystem {
        switch self {
        case .switchKeys, .switchTitleKeys, .switchFirmware: .nintendoSwitch
        case .wiiuKeys: .wiiu
        case .ps2BIOS: .ps2
        case .n3dsKeys, .n3dsSeeds: .n3ds
        case .dsBIOS: .nds
        case .ps1BIOS: .ps1
        case .gbaBIOS: .gba
        case .vitaKeys: .vita
        }
    }

    var title: String {
        switch self {
        case .switchKeys: "Keys (prod.keys)"
        case .switchTitleKeys: "Title keys (title.keys)"
        case .switchFirmware: "Firmware"
        case .wiiuKeys: "Disc keys (keys.txt)"
        case .ps2BIOS: "BIOS"
        case .n3dsKeys: "Keys (aes_keys.txt)"
        case .n3dsSeeds: "Seeds (seeddb.bin or .dat)"
        case .dsBIOS: "BIOS and firmware"
        case .ps1BIOS: "BIOS"
        case .gbaBIOS: "BIOS (gba_bios.bin)"
        case .vitaKeys: "Keys (vita_keys.txt)"
        }
    }

    enum Need { case required, recommended, optional }

    var need: Need {
        switch self {
        case .switchKeys, .ps2BIOS: .required
        case .switchFirmware: .recommended
        default: .optional
        }
    }

    /// When the file matters, in one sentence.
    var detail: String {
        switch self {
        case .switchKeys: "Needed for Switch games (NSP and XCI). Homebrew NRO files run without it."
        case .switchTitleKeys: "Only for games whose ticket isn't inside the NSP."
        case .switchFirmware: "System fonts and applets some games need. A folder or ZIP of the firmware's .nca files."
        case .wiiuKeys: "Only for encrypted disc images (WUD, WUX). WUA files and installed game folders run without keys."
        case .ps2BIOS: "Needed for PS2 games. A 4 MB .bin file dumped from your own PS2."
        case .n3dsKeys: "Only for encrypted games. Texel decrypts them once on your iPhone with these keys, dumped from your own 3DS. Decrypted games run without it."
        case .n3dsSeeds: "Only for encrypted games that use a seed (some downloaded games): a seeddb.bin, or a game's own seed file named after its title ID (00040000001BEF00.dat). Seeds you add are kept together."
        case .dsBIOS: "Not needed: Texel includes a free replacement. The originals improve compatibility with a few games."
        case .ps1BIOS: "Not needed: Texel includes a replacement. The original improves compatibility with a few games."
        case .gbaBIOS: "Not needed: Texel includes a replacement. The original shows the boot logo and helps a few games."
        case .vitaKeys: "Only for protected games (a folder with sce_pfs). Texel decrypts them on your iPhone with these keys. Decrypted games run without it."
        }
    }

    var allowsMultiple: Bool { self == .ps2BIOS || self == .dsBIOS || self == .ps1BIOS || self == .n3dsSeeds }
    var contentTypes: [UTType] { self == .switchFirmware ? [.folder, .zip] : [.item] }

    // MARK: Where each file lives

    private static var support: URL { URL.applicationSupportDirectory }
    private static var system: URL { support.appending(path: "System", directoryHint: .isDirectory) }
    private static var switchFirmwareFolder: URL {
        SwitchCore.dataDirectory.appending(path: "bis/system/Contents/registered", directoryHint: .isDirectory)
    }
    private static var ps2BIOSFolder: URL { system.appending(path: "pcsx2/bios", directoryHint: .isDirectory) }
    /// The Wii U core adopts keys from this folder before each launch (MuffinEMU's IOSTitleLaunch_AdoptDroppedKeys);
    /// its own copy sits in its user data folder, `WiiU/mlc`.
    private static var wiiuKeysFile: URL { support.appending(path: "WiiU/keys/keys.txt") }
    private static var wiiuEngineKeys: URL { support.appending(path: "WiiU/mlc/keys.txt") }
    /// The player's 3DS keys: Azahar reads them, and Texel decrypts encrypted games with them (`N3DSDecryption`).
    static var n3dsKeysFile: URL { system.appending(path: "Azahar/sysdata/aes_keys.txt") }
    /// Seeds for games with seed crypto, read while decrypting them (`N3DSDecryption`).
    static var n3dsSeedsFile: URL { system.appending(path: "Azahar/sysdata/seeddb.bin") }
    /// The player's Vita keys, read when a protected Vita game is decrypted on the phone (`VitaDecryption`).
    static var vitaKeysFile: URL { system.appending(path: "vita/vita_keys.txt") }
    private static let dsFiles: [Int: String] = [16_384: "bios7.bin", 4_096: "bios9.bin",
                                                 131_072: "firmware.bin", 262_144: "firmware.bin", 524_288: "firmware.bin"]
    private static let ps1Names = ["scph5500.bin", "scph5501.bin", "scph5502.bin", "scph1001.bin", "scph7001.bin", "scph101.bin",
                                   "scph7003.bin", "scph7502.bin", "scph1000.bin", "scph3500.bin"]

    /// What is installed now, by name. Empty when nothing is.
    var installed: [String] {
        let fm = FileManager.default
        func names(_ folder: URL, _ keep: (String) -> Bool) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter(keep).sorted()
        }
        func file(_ url: URL) -> [String] { fm.fileExists(atPath: url.path) ? [url.lastPathComponent] : [] }
        switch self {
        case .switchKeys: return file(SwitchCore.keysURL)
        case .switchTitleKeys: return file(SwitchCore.keysURL.deletingLastPathComponent().appending(path: "title.keys"))
        case .switchFirmware:
            let count = names(Self.switchFirmwareFolder) { $0.hasSuffix(".nca") }.count
            return count > 0 ? [String(format: "%lld system files".localized, count)] : []
        case .wiiuKeys: return file(Self.wiiuKeysFile) + (fm.fileExists(atPath: Self.wiiuKeysFile.path) ? [] : file(Self.wiiuEngineKeys))
        case .ps2BIOS: return names(Self.ps2BIOSFolder) { $0.lowercased().hasSuffix(".bin") }
        case .n3dsKeys: return file(Self.n3dsKeysFile)
        case .n3dsSeeds: return file(Self.n3dsSeedsFile)
        case .dsBIOS: return names(Self.system) { ["bios7.bin", "bios9.bin", "firmware.bin"].contains($0) }
        case .ps1BIOS: return names(Self.system) { Self.ps1Names.contains($0) }
        case .gbaBIOS: return file(Self.system.appending(path: "gba_bios.bin"))
        case .vitaKeys: return file(Self.vitaKeysFile)
        }
    }

    enum ImportError: LocalizedError {
        case wrongFile(String)
        var errorDescription: String? { if case .wrongFile(let text) = self { text } else { nil } }
    }

    // MARK: Install and remove

    /// Checks and copies the chosen files. Throws with a sentence for the player when a file isn't the right kind.
    /// Returns a note for the player when the file went in but something is still missing (the Vita keys).
    @discardableResult
    func install(_ urls: [URL]) throws -> String? {
        var note: String?
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            switch self {
            case .switchKeys:
                do { try SwitchCore.importKeys(url) } catch {
                    throw ImportError.wrongFile("That isn't a prod.keys file. It's a text file with a header_key line, dumped from your Switch.".localized)
                }
            case .switchTitleKeys:
                let text = try Self.text(url, limit: 4 << 20)
                guard Self.lines(text).contains(where: { Self.isKeyPair($0, nameLength: 32, valueLength: 32) }) else {
                    throw ImportError.wrongFile("That isn't a title.keys file. Each line is a 32-character rights ID, =, and a 32-character key.".localized)
                }
                try Self.publish(Data(text.utf8), to: SwitchCore.keysURL.deletingLastPathComponent().appending(path: "title.keys"))
            case .switchFirmware:
                try Self.installSwitchFirmware(from: url)
            case .wiiuKeys:
                let text = try Self.text(url, limit: 1 << 20)
                guard Self.lines(text).contains(where: { Self.isHex($0, length: 32) }) else {
                    throw ImportError.wrongFile("That isn't a keys.txt. Each key is 32 hexadecimal characters on its own line.".localized)
                }
                try Self.publish(Data(text.utf8), to: Self.wiiuKeysFile)
            case .ps2BIOS:
                guard Self.size(url) == 4 << 20 else {
                    throw ImportError.wrongFile(String(format: "%@ isn't a PS2 BIOS. A PS2 BIOS dump is exactly 4 MB.".localized, url.lastPathComponent))
                }
                let name = url.pathExtension.lowercased() == "bin" ? url.lastPathComponent : url.lastPathComponent + ".bin"
                try Self.publish(Data(contentsOf: url), to: Self.ps2BIOSFolder.appending(path: name))
            case .n3dsKeys:
                let text = try Self.text(url, limit: 1 << 20)
                guard Self.lines(text).contains(where: { $0.lowercased().hasPrefix("slot0x") && $0.contains("=") }) else {
                    throw ImportError.wrongFile("That isn't an aes_keys.txt. Its lines start with slot0x, such as slot0x25KeyX=.".localized)
                }
                try Self.publish(Data(text.utf8), to: Self.n3dsKeysFile)
                // The decryption library's own parser: say which keys encrypted games would still need.
                if let missing = try? N3DSDecryption.missingKeys(inKeysText: text), !missing.isEmpty {
                    note = String(format: "3DS keys added, but some encrypted games also need these keys, which the file doesn't have: %@. Add them to aes_keys.txt and import it again.".localized,
                                  missing.joined(separator: ", "))
                }
            case .n3dsSeeds:
                // A seeddb.bin or a single game's seed ("<title ID>.dat"); added to the seeds Texel already has.
                do {
                    try N3DSSeeds.add(from: url, to: Self.n3dsSeedsFile)
                } catch {
                    throw ImportError.wrongFile(String(format: "%@ isn't a seeddb.bin or a game's seed file (<title ID>.dat).".localized, url.lastPathComponent))
                }
            case .dsBIOS:
                guard let name = Self.size(url).flatMap({ Self.dsFiles[$0] }) else {
                    throw ImportError.wrongFile(String(format: "%@ isn't a DS BIOS or firmware dump (bios7.bin is 16 KB, bios9.bin 4 KB, firmware.bin 128–512 KB).".localized, url.lastPathComponent))
                }
                try Self.publish(Data(contentsOf: url), to: Self.system.appending(path: name))
            case .ps1BIOS:
                guard Self.size(url) == 512 << 10 else {
                    throw ImportError.wrongFile(String(format: "%@ isn't a PlayStation BIOS. Those dumps are exactly 512 KB.".localized, url.lastPathComponent))
                }
                let lower = url.lastPathComponent.lowercased()
                try Self.publish(Data(contentsOf: url), to: Self.system.appending(path: Self.ps1Names.contains(lower) ? lower : "scph5501.bin"))
            case .gbaBIOS:
                guard Self.size(url) == 16 << 10 else {
                    throw ImportError.wrongFile(String(format: "%@ isn't a GBA BIOS. That dump is exactly 16 KB.".localized, url.lastPathComponent))
                }
                try Self.publish(Data(contentsOf: url), to: Self.system.appending(path: "gba_bios.bin"))
            case .vitaKeys:
                let text = try Self.text(url, limit: 1 << 20)
                // The decryption library's own parser, so a file that imports is one it can use.
                let missing: [String]
                do { missing = try VitaDecryption.missingGameKeys(inKeysText: text) } catch let failure as VitaDecryption.Failure {
                    throw ImportError.wrongFile(failure.status == VITA_ERR_KEYS_FILE && failure.message.contains("line")
                        ? String(format: "That Vita keys file has a problem: %@".localized, failure.message)
                        : "That isn't a Vita keys file. Each line is a key name, =, and the key in hexadecimal.".localized)
                }
                try Self.publish(Data(text.utf8), to: Self.vitaKeysFile)
                if !missing.isEmpty {
                    note = String(format: "Vita keys added, but protected games also need these keys, which the file doesn't have: %@. Add them to vita_keys.txt and import it again.".localized,
                                  missing.joined(separator: ", "))
                }
            }
        }
        return note
    }

    func remove() {
        let fm = FileManager.default
        switch self {
        case .switchKeys: try? fm.removeItem(at: SwitchCore.keysURL)
        case .switchTitleKeys: try? fm.removeItem(at: SwitchCore.keysURL.deletingLastPathComponent().appending(path: "title.keys"))
        case .switchFirmware:
            for name in (try? fm.contentsOfDirectory(atPath: Self.switchFirmwareFolder.path)) ?? [] where name.hasSuffix(".nca") {
                try? fm.removeItem(at: Self.switchFirmwareFolder.appending(path: name))
            }
        case .wiiuKeys:
            // The core would copy its own file back on the next launch, so both go.
            try? fm.removeItem(at: Self.wiiuKeysFile)
            try? fm.removeItem(at: Self.wiiuEngineKeys)
        case .ps2BIOS:
            for name in installed { try? fm.removeItem(at: Self.ps2BIOSFolder.appending(path: name)) }
        case .n3dsKeys: try? fm.removeItem(at: Self.n3dsKeysFile)
        case .n3dsSeeds: try? fm.removeItem(at: Self.n3dsSeedsFile)
        case .dsBIOS, .ps1BIOS: for name in installed { try? fm.removeItem(at: Self.system.appending(path: name)) }
        case .gbaBIOS: try? fm.removeItem(at: Self.system.appending(path: "gba_bios.bin"))
        case .vitaKeys: try? fm.removeItem(at: Self.vitaKeysFile)
        }
    }

    // MARK: Helpers

    private static func size(_ url: URL) -> Int? { (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize }

    private static func text(_ url: URL, limit: Int) throws -> String {
        guard let size = size(url), size <= limit, let text = String(data: try Data(contentsOf: url), encoding: .utf8) else {
            throw ImportError.wrongFile(String(format: "%@ isn't a text key file.".localized, url.lastPathComponent))
        }
        return text
    }

    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { line in
            String(line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "").trimmingCharacters(in: .whitespaces)
        }
    }

    private static func isHex(_ text: some StringProtocol, length: Int) -> Bool {
        text.utf8.count == length && text.allSatisfy(\.isHexDigit)
    }

    private static func isKeyPair(_ line: String, nameLength: Int, valueLength: Int) -> Bool {
        let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        return pair.count == 2 && isHex(pair[0], length: nameLength) && isHex(pair[1], length: valueLength)
    }

    /// Writes beside the destination and then swaps it in, kept out of backups (these are the player's own dumps and
    /// can be imported again).
    private static func publish(_ data: Data, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var staged = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString)")
        try data.write(to: staged)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try staged.setResourceValues(values)
        if fm.fileExists(atPath: destination.path) { _ = try fm.replaceItemAt(destination, withItemAt: staged) }
        else { try fm.moveItem(at: staged, to: destination) }
    }

    /// Installs the way MeloNX's ContentManager.InstallFirmware does: every .nca of the firmware (".cnmt" dropped from
    /// its name) becomes `registered/<id>.nca/00`. Unpacked into a fresh folder first, so a bad source leaves the
    /// installed firmware as it was.
    private static func installSwitchFirmware(from source: URL) throws {
        let fm = FileManager.default
        let staging = SwitchCore.dataDirectory.appending(path: "bis/system/Contents/texel-firmware-staging", directoryHint: .isDirectory)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        func target(for path: String) -> URL? {
            var parts = path.replacingOccurrences(of: ".cnmt", with: "").split(separator: "/").map(String.init)
            if parts.last == "00" { parts.removeLast() }
            guard let name = parts.last, name.hasSuffix(".nca"), !name.hasPrefix("."), !parts.contains("__MACOSX") else { return nil }
            return staging.appending(path: name, directoryHint: .isDirectory).appending(path: "00")
        }
        var count = 0
        if (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let items = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey])
            while let item = items?.nextObject() as? URL {
                guard (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      let out = target(for: item.path.replacingOccurrences(of: source.path, with: "")) else { continue }
                try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: item, to: out)
                count += 1
            }
        } else {
            let archive = try Archive(url: source, accessMode: .read)
            for entry in archive where entry.type == .file {
                guard !entry.path.contains(".."), let out = target(for: entry.path) else { continue }
                _ = try archive.extract(entry, to: out)
                count += 1
            }
        }
        // A full system update has a couple of hundred files; anything this small isn't firmware.
        guard count >= 50 else {
            throw ImportError.wrongFile(String(format: "That doesn't look like Switch firmware: it has %lld .nca files, and firmware has over a hundred.".localized, count))
        }
        // Firmware newer than the player's keys can't be read, and installing it stops every Switch game (the core
        // opens the firmware's time zone archive at boot). Compare the newest key the firmware uses with the keys.
        guard let keys = SwitchKeyInfo(url: SwitchCore.keysURL) else {
            throw ImportError.wrongFile("Add your prod.keys first. Texel needs them to read the firmware.".localized)
        }
        var needed = 0
        for case let file as URL in fm.enumerator(at: staging, includingPropertiesForKeys: nil)?.allObjects ?? [] where file.lastPathComponent == "00" {
            guard let generation = keys.keyGeneration(ofNCA: file) else {
                throw ImportError.wrongFile("Your prod.keys can't read this firmware. Dump the keys and the firmware from the same Switch.".localized)
            }
            needed = max(needed, generation)
        }
        guard needed <= keys.newestMasterKey else {
            throw ImportError.wrongFile(String(format: "This firmware is newer than your keys: it needs master key %02x, and your prod.keys go up to %02x. Dump prod.keys again from a Switch on this firmware version or later, add them, then add the firmware.".localized, needed, keys.newestMasterKey))
        }
        let registered = switchFirmwareFolder
        try? fm.removeItem(at: registered)
        try fm.createDirectory(at: registered.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: staging, to: registered)
        var folder = registered
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }
}

/// Settings → System files: keys, BIOS and firmware from the player's own consoles, in one place.
struct SystemFilesView: View {
    @State private var importing: SystemFile?
    /// What the open picker is for. Kept apart from `importing`, which the picker clears as it closes, before its result arrives.
    @State private var target: SystemFile?
    @State private var working: SystemFile?
    @State private var message: String?
    @State private var revision = 0

    private let leftSystems: [GameSystem] = [.nintendoSwitch, .wiiu, .ps2]
    private let rightSystems: [GameSystem] = [.n3ds, .nds, .ps1, .gba]

    var body: some View {
        AdaptiveForm {
            Section {
                Text("Texel never includes or downloads these files. Dump them from consoles you own, then add them here. Most games run without any of them.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(leftSystems, id: \.self) { section($0) }
            Section {
                ForEach(SystemFile.allCases.filter { $0.system == .vita }) { row($0) }
                NavigationLink { VitaSystemSettings() } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Firmware (optional)")
                        Text("Not needed: Texel runs Vita games with built-in system services.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("PlayStation Vita") }
        } trailing: {
            ForEach(rightSystems, id: \.self) { section($0) }
        }
        .id(revision)
        .navigationTitle("System files")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } }),
                      allowedContentTypes: target?.contentTypes ?? [.item],
                      allowsMultipleSelection: target?.allowsMultiple ?? false) { result in
            guard let file = target else { return }
            importing = nil
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            working = file
            Task.detached(priority: .userInitiated) {
                let outcome: String?
                do { outcome = try file.install(urls) } catch { outcome = error.localizedDescription }
                await MainActor.run {
                    working = nil
                    message = outcome ?? String(format: "%@ %@ added.".localized, file.system.name, file.title.localized.lowercased())
                    revision += 1
                }
            }
        }
        .alert((message ?? "").localized, isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    private func section(_ system: GameSystem) -> some View {
        Section(system.name) {
            ForEach(SystemFile.allCases.filter { $0.system == system }) { row($0) }
        }
    }

    private func row(_ file: SystemFile) -> some View {
        let installed = file.installed
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(file.title.localized).font(.body.weight(.semibold))
                Spacer(minLength: 6)
                if working == file {
                    ProgressView().controlSize(.small)
                } else if !installed.isEmpty {
                    Label("Added", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon)
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.v)
                } else {
                    Text(file.need == .required ? "Needed" : file.need == .recommended ? "Recommended" : "Optional")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(file.need == .required ? Theme.rose : .secondary)
                }
            }
            Text(file.detail.localized).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !installed.isEmpty {
                Text(installed.joined(separator: ", ")).font(Theme.mono(11)).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 10) {
                Button(installed.isEmpty ? "Add…" : "Replace…") { target = file; importing = file }
                    .buttonStyle(.bordered)
                if !installed.isEmpty {
                    Button("Remove", role: .destructive) { file.remove(); revision += 1 }
                        .buttonStyle(.bordered)
                }
            }
            .disabled(working != nil)
            .font(.subheadline)
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("systemFiles." + file.rawValue)
    }
}

/// What a prod.keys file can open: the NCA header key and the newest master key.
struct SwitchKeyInfo {
    let headerKey: [UInt8]
    let newestMasterKey: Int

    init?(url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var header: [UInt8]?
        var newest = -1
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            if pair[0] == "header_key", pair[1].count == 64 { header = Self.bytes(pair[1]) }
            if pair[0].hasPrefix("master_key_"), pair[1].count == 32, Self.bytes(pair[1]) != nil,
               let index = Int(pair[0].dropFirst("master_key_".count), radix: 16) {
                newest = max(newest, index)
            }
        }
        guard let header, header.count == 32, newest >= 0 else { return nil }
        headerKey = header
        newestMasterKey = newest
    }

    private static func bytes(_ hex: String) -> [UInt8]? {
        var out: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    /// The master key an NCA is encrypted with, from its header (AES-128-XTS with the header key, 0x200-byte sectors,
    /// big-endian sector tweak). Nil when the header doesn't decrypt to "NCA3", that is, the keys don't fit.
    func keyGeneration(ofNCA url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 0x400), data.count == 0x400 else { return nil }
        let sector = decryptSector(Array(data[0x200..<0x400]), index: 1)
        guard sector.count == 0x200, Array(sector[0..<4]) == Array("NCA3".utf8) else { return nil }
        let generation = max(Int(sector[0x06]), Int(sector[0x20]))
        return max(0, generation - 1)
    }

    private func decryptSector(_ cipher: [UInt8], index: UInt64) -> [UInt8] {
        let dataKey = Array(headerKey[0..<16]), tweakKey = Array(headerKey[16..<32])
        var tweak = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { tweak[15 - i] = UInt8((index >> (8 * UInt64(i))) & 0xff) }
        tweak = Self.aes(tweak, key: tweakKey, operation: CCOperation(kCCEncrypt))
        var plain: [UInt8] = []
        for block in stride(from: 0, to: cipher.count, by: 16) {
            var chunk = Array(cipher[block..<block + 16])
            for i in 0..<16 { chunk[i] ^= tweak[i] }
            chunk = Self.aes(chunk, key: dataKey, operation: CCOperation(kCCDecrypt))
            for i in 0..<16 { chunk[i] ^= tweak[i] }
            plain += chunk
            // Multiply the tweak by x in GF(2^128), little-endian.
            var carry: UInt8 = 0
            for i in 0..<16 {
                let next = tweak[i] >> 7
                tweak[i] = (tweak[i] << 1) | carry
                carry = next
            }
            if carry != 0 { tweak[0] ^= 0x87 }
        }
        return plain
    }

    private static func aes(_ input: [UInt8], key: [UInt8], operation: CCOperation) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 16)
        var moved = 0
        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, 16, nil, input, 16, &output, 16, &moved)
        return output
    }
}
