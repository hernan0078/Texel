import Foundation
import Observation
import ZIPFoundation

import SwiftUI

enum ControllerDisplay: String { case skin, overlay }

/// How the full-screen overlay's buttons look: the console's own controls (its colours, d-pad and plates) made
/// see-through, plain clear glass, or glass tinted in a colour the player picks.
enum OverlayLook: String, CaseIterable, Identifiable {
    /// `white` draws the console's own buttons in white plastic with grey letters (like the white Wii U GamePad).
    case console, white, clear, tinted
    var id: Self { self }
    /// The console's own button shapes, in its colours or in white.
    var usesConsoleButtons: Bool { self == .console || self == .white }
    var name: String {
        switch self {
        case .console: "Console"
        case .white: "White"
        case .clear: "Clear"
        case .tinted: "Tinted"
        }
    }
}

/// Which on-screen controller each system uses, and the skins the user has imported.
@Observable
final class SkinStore {
    private(set) var imported: [DeltaSkin] = []
    /// Bumped when a selection changes so views re-read it.
    private(set) var revision = 0

    @ObservationIgnored private let fm = FileManager.default

    private var folder: URL {
        let url = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Skins", isDirectory: true)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    init() { reload() }

    private func reload() {
        let folders = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        imported = folders.compactMap(DeltaSkin.load).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Tells views that read a setting kept here to read it again.
    func bump() { revision += 1 }

    // MARK: Selection

    private func key(_ system: GameSystem) -> String { "skin.\(system.rawValue)" }

    /// "builtin:<id>" or "import:<folder>". Defaults to the console's original housing.
    func selection(for system: GameSystem) -> String {
        _ = revision
        let saved = UserDefaults.standard.string(forKey: key(system)) ?? "builtin:original"
        if system == .gb, saved.hasPrefix("builtin:") { return "builtin:original" }
        return saved
    }

    func select(_ value: String, for system: GameSystem) {
        UserDefaults.standard.set(value, forKey: key(system))
        setDisplay(.skin, for: system)
    }

    func display(for system: GameSystem) -> ControllerDisplay {
        _ = revision
        return ControllerDisplay(rawValue: UserDefaults.standard.string(forKey: "controls.display." + system.rawValue) ?? "") ?? .skin
    }

    func setDisplay(_ value: ControllerDisplay, for system: GameSystem) {
        UserDefaults.standard.set(value.rawValue, forKey: "controls.display." + system.rawValue)
        revision += 1
    }

    func opacity(for system: GameSystem) -> Double {
        _ = revision
        return min(1, max(0.1, UserDefaults.standard.object(forKey: "controls.opacity." + system.rawValue) as? Double ?? 0.60))
    }

    func setOpacity(_ value: Double, for system: GameSystem) {
        UserDefaults.standard.set(min(1, max(0.1, value)), forKey: "controls.opacity." + system.rawValue)
        revision += 1
    }

    func overlayLook(for system: GameSystem) -> OverlayLook {
        _ = revision
        return OverlayLook(rawValue: UserDefaults.standard.string(forKey: "controls.look." + system.rawValue) ?? "") ?? .console
    }

    func setOverlayLook(_ look: OverlayLook, for system: GameSystem) {
        UserDefaults.standard.set(look.rawValue, forKey: "controls.look." + system.rawValue)
        revision += 1
    }

    /// The tint of the tinted overlay, as 0xRRGGBB. Each console starts from a colour of its own.
    func overlayTint(for system: GameSystem) -> Color {
        _ = revision
        let saved = UserDefaults.standard.object(forKey: "controls.tint." + system.rawValue) as? Int
        return Color(hex: UInt32(saved ?? Self.defaultTint(for: system)))
    }

    func setOverlayTint(_ color: Color, for system: GameSystem) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        let hex = (Int((r * 255).rounded()) << 16) | (Int((g * 255).rounded()) << 8) | Int((b * 255).rounded())
        UserDefaults.standard.set(hex, forKey: "controls.tint." + system.rawValue)
        revision += 1
    }

    static func defaultTint(for system: GameSystem) -> Int {
        switch system {
        case .gba: 0x8A5CF6
        case .nes: 0xC8302A
        case .snes: 0x7D6FD8
        case .n64: 0x2F64D6
        case .genesis: 0x3A3A42
        case .gb: 0x6E8F2E
        case .gbc: 0x6A3FD0
        case .nds: 0x5F7FA8
        default: 0x6E5CF0
        }
    }

    func screenLayout(for system: GameSystem) -> DualScreenLayout {
        _ = revision
        if let raw = UserDefaults.standard.string(forKey: "screens.landscape." + system.rawValue),
           let layout = DualScreenLayout(rawValue: raw) { return layout }
        if system == .nds, UserDefaults.standard.string(forKey: "coreOption.melonds_screen_layout") == "Left/Right" { return .sideBySide }
        // The 3DS starts with ZETA's arrangement: the touch screen at the top right, the buttons under it.
        return system == .n3ds ? .touchTopRight : .largeRight
    }

    func setScreenLayout(_ layout: DualScreenLayout, for system: GameSystem) {
        UserDefaults.standard.set(layout.rawValue, forKey: "screens.landscape." + system.rawValue)
        revision += 1
    }

    /// Existing owners can still play with a previously selected legacy theme.
    func builtIn(for system: GameSystem, isPro: Bool) -> PadStyle {
        let id = selection(for: system).replacingOccurrences(of: "builtin:", with: "")
        // Anything unknown, including an imported skin with no layout for this orientation, uses the original.
        let style = PadStyle.choices(for: system).first { $0.id == id }
            ?? PadStyle.legacy.first { $0.id == id }.map { PadStyle.themed($0, on: .original(for: system), system: system) }
        guard let style, isPro || !style.isPro else {
            return .original(for: system)
        }
        return style
    }

    /// The imported skin layout for a system and orientation, when one is selected and has that orientation.
    func importedLayout(for system: GameSystem, landscape: Bool, duo: DuoSkinDisplay? = nil) -> DeltaSkin.Layout? {
        let value = selection(for: system)
        guard value.hasPrefix("import:") else { return nil }
        let id = String(value.dropFirst("import:".count))
        return imported.first { $0.id == id }?.layout(landscape: landscape, duo: duo)
    }

    func skins(for system: GameSystem) -> [DeltaSkin] {
        imported.filter { $0.systems.contains(system) }
    }

    // MARK: Import

    enum ImportError: LocalizedError {
        case unreadable, unsupported(String)
        var errorDescription: String? {
            switch self {
            case .unreadable: "That file isn't a skin Texel can read.".localized
            case .unsupported(let name): String(format: "%@ is for a system Texel doesn't have skins for yet.".localized, name)
            }
        }
    }

    /// Unpacks a `.deltaskin` file into the skins folder. Returns the skin's name.
    @discardableResult
    func importSkin(from url: URL) throws -> String {
        try importController(from: url).name
    }

    func importController(from url: URL) throws -> DeltaSkin {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let target = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.unzipItem(at: url, to: target)
        } catch {
            try? fm.removeItem(at: target)
            throw ImportError.unreadable
        }
        // Some skins are zipped with their folder; lift a single inner folder up.
        if !fm.fileExists(atPath: target.appendingPathComponent("info.json").path),
           let inner = (try? fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil))?
            .first(where: { fm.fileExists(atPath: $0.appendingPathComponent("info.json").path) }) {
            for file in (try? fm.contentsOfDirectory(at: inner, includingPropertiesForKeys: nil)) ?? [] {
                try? fm.moveItem(at: file, to: target.appendingPathComponent(file.lastPathComponent))
            }
        }
        guard let skin = DeltaSkin.load(folder: target) else {
            try? fm.removeItem(at: target)
            throw ImportError.unreadable
        }
        guard !skin.systems.isEmpty else {
            try? fm.removeItem(at: target)
            throw ImportError.unsupported(skin.name)
        }
        reload()
        return skin
    }

    func delete(_ skin: DeltaSkin) {
        try? fm.removeItem(at: skin.folder)
        for system in GameSystem.allCases where selection(for: system) == "import:\(skin.id)" {
            select("builtin:original", for: system)
        }
        reload()
    }
}
