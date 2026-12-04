import Foundation
import GameController
import Observation

/// A button on a modern controller that can be given a different job.
/// The d-pad and sticks keep their meaning; Menu belongs to Texel's own in-game menu.
enum PadSource: String, CaseIterable, Codable, Identifiable {
    case south, east, west, north, l1, r1, l2, r2, l3, r3, options

    var id: String { rawValue }

    var title: String {
        switch self {
        case .south: "A · bottom"
        case .east: "B · right"
        case .west: "X · left"
        case .north: "Y · top"
        case .l1: "L1 · left bumper"
        case .r1: "R1 · right bumper"
        case .l2: "L2 · left trigger"
        case .r2: "R2 · right trigger"
        case .l3: "L3 · left stick press"
        case .r3: "R3 · right stick press"
        case .options: "Options"
        }
    }

    /// The short glyph drawn on the controller.
    var glyph: String {
        switch self {
        case .south: "A"
        case .east: "B"
        case .west: "X"
        case .north: "Y"
        case .options: "≡"
        default: rawValue.uppercased()
        }
    }

    func isPressed(on pad: GCExtendedGamepad) -> Bool {
        switch self {
        case .south: pad.buttonA.isPressed
        case .east: pad.buttonB.isPressed
        case .west: pad.buttonX.isPressed
        case .north: pad.buttonY.isPressed
        case .l1: pad.leftShoulder.isPressed
        case .r1: pad.rightShoulder.isPressed
        case .l2: pad.leftTrigger.isPressed
        case .r2: pad.rightTrigger.isPressed
        case .l3: pad.leftThumbstickButton?.isPressed == true
        case .r3: pad.rightThumbstickButton?.isPressed == true
        case .options: pad.buttonOptions?.isPressed == true
        }
    }

    /// What the button does with no profile. Buttons map by position: south is libretro B, east is A.
    /// Consoles without a second pair of triggers fold L2 and R2 into L and R.
    func standardTarget(for system: GameSystem) -> RetroPad? {
        if system == .n64 {
            switch self {
            case .l1: return .select  // Mupen's independent C-button layout assigns L here.
            case .r1: return .r2
            case .options: return .start
            default: break
            }
        }
        let extended = system.hasExtendedPad
        return switch self {
        case .south: .b
        case .east: .a
        case .west: .y
        case .north: .x
        case .l1: .l
        case .r1: .r
        case .l2: extended ? .l2 : .l
        case .r2: extended ? .r2 : .r
        case .l3: extended ? .l3 : nil
        case .r3: extended ? .r3 : nil
        case .options: .select
        }
    }
}

extension GameSystem {
    /// The console's own buttons that a controller button can be pointed at, with the names printed on the hardware.
    var padButtons: [(button: RetroPad, name: String)] {
        switch self {
        case .nes, .gb, .gbc:
            [(.a, "A"), (.b, "B"), (.select, "Select"), (.start, "Start")]
        case .gba:
            [(.a, "A"), (.b, "B"), (.l, "L"), (.r, "R"), (.select, "Select"), (.start, "Start")]
        case .snes, .nds:
            [(.a, "A"), (.b, "B"), (.x, "X"), (.y, "Y"), (.l, "L"), (.r, "R"), (.select, "Select"), (.start, "Start")]
        case .n3ds:
            [(.a, "A"), (.b, "B"), (.x, "X"), (.y, "Y"), (.l, "L"), (.r, "R"), (.l2, "ZL"), (.r2, "ZR"), (.select, "Select"), (.start, "Start")]
        case .genesis:
            [(.y, "A"), (.b, "B"), (.a, "C"), (.l, "X"), (.x, "Y"), (.r, "Z"), (.select, "Mode"), (.start, "Start")]
        case .n64:
            [(.b, "A"), (.y, "B"), (.l2, "Z"), (.select, "L"), (.r2, "R"), (.start, "Start"),
             (.x, "C up"), (.a, "C down"), (.l, "C left"), (.r, "C right")]
        case .dreamcast:
            [(.b, "A"), (.a, "B"), (.y, "X"), (.x, "Y"), (.l2, "L"), (.r2, "R"), (.start, "Start")]
        case .ps1, .ps2:
            [(.b, "Cross"), (.a, "Circle"), (.y, "Square"), (.x, "Triangle"), (.l, "L1"), (.r, "R1"), (.l2, "L2"), (.r2, "R2"),
             (.l3, "L3"), (.r3, "R3"), (.select, "Select"), (.start, "Start")]
        case .psp, .vita:
            [(.b, "Cross"), (.a, "Circle"), (.y, "Square"), (.x, "Triangle"), (.l, "L"), (.r, "R"), (.select, "Select"), (.start, "Start")]
        case .gamecube:
            [(.a, "A"), (.b, "B"), (.x, "X"), (.y, "Y"), (.l2, "L"), (.r2, "R"), (.r, "Z"), (.start, "Start")]
        case .wii:
            [(.a, "A"), (.b, "B"), (.x, "C"), (.y, "Z"), (.l, "Minus"), (.r, "Plus"), (.start, "1"), (.select, "2"),
             (.r2, "Shake Remote"), (.l2, "Shake Nunchuk"), (.l3, "Hold for Nunchuk swing")]
        case .wiiu, .nintendoSwitch:
            [(.a, "A"), (.b, "B"), (.x, "X"), (.y, "Y"), (.l, "L"), (.r, "R"), (.l2, "ZL"), (.r2, "ZR"),
             (.l3, "Left stick button"), (.r3, "Right stick button"), (.select, "Minus"), (.start, "Plus")]
        }
    }

    var supportsMapping: Bool { !padButtons.isEmpty }

    /// A pair of triggers can open rewind when the console and the player's custom bindings leave it available.
    func allowsTriggerRewind(using profile: MappingProfile?) -> Bool {
        guard supportsRewind, !padButtons.contains(where: { $0.button == .l2 || $0.button == .r2 }) else { return false }
        return [PadSource.l2, .r2].allSatisfy { source in
            guard let target = profile?.target(for: source) else { return true }
            return target == source.standardTarget(for: self)
        }
    }

    /// Systems whose core takes the full twin-stick pad.
    var hasExtendedPad: Bool {
        switch self {
        case .dreamcast, .ps1, .n64, .ps2, .psp, .gamecube, .wii, .wiiu, .nintendoSwitch, .n3ds: true
        default: false
        }
    }

    func padButtonName(_ button: RetroPad?) -> String {
        guard let button else { return "Nothing" }
        return padButtons.first { $0.button == button }?.name ?? "Nothing"
    }
}

/// A named set of button assignments for one console.
struct MappingProfile: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var system: GameSystem
    /// Controller button to the console button's libretro id. -1 means the button does nothing.
    /// A button that isn't listed keeps its standard job.
    var assignments: [String: Int] = [:]

    func target(for source: PadSource) -> RetroPad? {
        guard let raw = assignments[source.rawValue] else { return source.standardTarget(for: system) }
        return raw < 0 ? nil : RetroPad(rawValue: UInt32(raw))
    }

    mutating func set(_ button: RetroPad?, for source: PadSource) {
        assignments[source.rawValue] = button.map { Int($0.rawValue) } ?? -1
    }

    var isStandard: Bool {
        PadSource.allCases.allSatisfy { target(for: $0) == $0.standardTarget(for: system) }
    }
}

/// Mapping profiles, the profile each console uses, and the profile a single game uses instead.
@Observable
final class MappingStore {
    private(set) var profiles: [MappingProfile] = []
    /// System raw value to profile id.
    private(set) var systemDefaults: [String: UUID] = [:]
    /// Game id to profile id.
    private(set) var gameChoices: [String: UUID] = [:]

    /// Without Pro: one profile per console. Per-game profiles and the 3D view are part of Pro.
    static let freeProfilesPerSystem = 1

    private struct Saved: Codable {
        var profiles: [MappingProfile]
        var systemDefaults: [String: UUID]
        var gameChoices: [String: UUID]
    }

    @ObservationIgnored private let file: URL = {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("mappings.json")
    }()

    init() {
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        profiles = saved.profiles
        systemDefaults = saved.systemDefaults
        gameChoices = saved.gameChoices
    }

    private func save() {
        let saved = Saved(profiles: profiles, systemDefaults: systemDefaults, gameChoices: gameChoices)
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: file, options: .atomic) }
    }

    func profiles(for system: GameSystem) -> [MappingProfile] {
        profiles.filter { $0.system == system }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func profile(_ id: UUID?) -> MappingProfile? {
        guard let id else { return nil }
        return profiles.first { $0.id == id }
    }

    func defaultProfile(for system: GameSystem) -> MappingProfile? { profile(systemDefaults[system.rawValue]) }

    /// The profile chosen for this game alone, if any.
    func choice(for game: Game) -> MappingProfile? {
        profile(gameChoices[game.id.uuidString]).flatMap { $0.system == game.system ? $0 : nil }
    }

    /// The profile in force when this game starts: its own when Pro, otherwise the console's.
    func active(for game: Game, isPro: Bool) -> MappingProfile? {
        (isPro ? choice(for: game) : nil) ?? defaultProfile(for: game.system)
    }

    @discardableResult
    func add(name: String, system: GameSystem, copying source: MappingProfile? = nil) -> MappingProfile {
        var profile = MappingProfile(name: name, system: system)
        profile.assignments = source?.assignments ?? [:]
        profiles.append(profile)
        // The first profile for a console becomes the one it uses.
        if systemDefaults[system.rawValue] == nil { systemDefaults[system.rawValue] = profile.id }
        save()
        return profile
    }

    func update(_ profile: MappingProfile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index] = profile
        save()
    }

    func delete(_ profile: MappingProfile) {
        profiles.removeAll { $0.id == profile.id }
        systemDefaults = systemDefaults.filter { $0.value != profile.id }
        gameChoices = gameChoices.filter { $0.value != profile.id }
        save()
    }

    func setDefault(_ profile: MappingProfile?, for system: GameSystem) {
        systemDefaults[system.rawValue] = profile?.id
        save()
    }

    func setChoice(_ profile: MappingProfile?, for game: Game) {
        gameChoices[game.id.uuidString] = profile?.id
        save()
    }
}
