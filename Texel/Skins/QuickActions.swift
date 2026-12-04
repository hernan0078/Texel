import SwiftUI

/// The shortcuts a built-in skin can carry in the strip of bezel under the game picture. The player picks four.
enum QuickAction: String, CaseIterable, Identifiable {
    case none, quickRewind, rewind, saveState, loadState, fastForward, controls, menu

    var id: Self { self }

    var name: String {
        switch self {
        case .none: "Nothing"
        case .quickRewind: "Quick rewind"
        case .rewind: "Rewind timeline"
        case .saveState: "Save state"
        case .loadState: "Load last save"
        case .fastForward: "Fast forward"
        case .controls: "Touch controls"
        case .menu: "Game menu"
        }
    }

    var symbol: String {
        switch self {
        case .none: ""
        case .quickRewind: "backward"
        case .rewind: "clock.arrow.circlepath"
        case .saveState: "square.and.arrow.down"
        case .loadState: "square.and.arrow.up"
        case .fastForward: "forward"
        case .controls: "gamecontroller"
        case .menu: "line.3.horizontal"
        }
    }

    static let defaults: [QuickAction] = [.quickRewind, .saveState, .loadState, .fastForward]
}

extension SkinStore {
    /// Whether built-in skins show the quick action strip under the picture. On unless the player turns it off.
    var showsQuickActions: Bool {
        _ = revision
        return UserDefaults.standard.object(forKey: "quickActions.shown") as? Bool ?? true
    }

    func setShowsQuickActions(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: "quickActions.shown")
        bump()
    }

    /// The four shortcuts, in order from left to right.
    var quickActions: [QuickAction] {
        _ = revision
        let saved = (UserDefaults.standard.stringArray(forKey: "quickActions.slots") ?? []).compactMap(QuickAction.init(rawValue:))
        return saved.count == 4 ? saved : QuickAction.defaults
    }

    func setQuickAction(_ action: QuickAction, at index: Int) {
        var slots = quickActions
        guard slots.indices.contains(index) else { return }
        slots[index] = action
        UserDefaults.standard.set(slots.map(\.rawValue), forKey: "quickActions.slots")
        bump()
    }

    /// What a built-in skin shows: the chosen shortcuts, or none when the strip is off.
    var activeQuickActions: [QuickAction] {
        showsQuickActions ? quickActions : []
    }

    /// The shortcuts this game's screen shows. Slots with something the game can't do stay empty, so every shortcut
    /// keeps its own place; the editor uses the same list, so it places the controls where the game will.
    func quickActions(for game: Game) -> [QuickAction] {
        game.supportsStateShortcuts ? activeQuickActions : activeQuickActions.map { $0.works(in: game) ? $0 : .none }
    }
}

extension QuickAction {
    /// Rewind, save states and fast forward need a core that can save and replay its state.
    func works(in game: Game) -> Bool {
        game.supportsStateShortcuts || self == .controls || self == .menu
    }
}
