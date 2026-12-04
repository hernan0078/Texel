import Foundation
import Observation

/// Screen-level state shared by the touch home and the controller grid.
@Observable
final class AppModel {
    enum LayoutMode: String, CaseIterable, Identifiable {
        case auto, touch, grid
        var id: String { rawValue }
        var label: String {
            switch self {
            case .auto: "Automatic"
            case .touch: "Touch"
            case .grid: "Grid"
            }
        }
    }

    /// Automatic switches to the grid whenever a controller is connected.
    var layoutMode: LayoutMode {
        didSet { UserDefaults.standard.set(layoutMode.rawValue, forKey: "layoutMode") }
    }

    /// The full-screen batch import flow.
    var showAddGames = false
    /// Files handed to the app from outside, waiting for the import flow to scan them.
    var pendingImports: [URL] = []
    var showPanel = false
    var showSettings = false
    var showAddApp = false
    var showPaywall = false
    var showSkins = false
    var showMapping = false
    var selectedGame: Game?
    var artworkSelection: ArtworkSelection?

    init() {
        let stored = UserDefaults.standard.string(forKey: "layoutMode") ?? ""
        layoutMode = LayoutMode(rawValue: stored) ?? .auto
        if ProcessInfo.processInfo.arguments.contains("-forceGrid") { layoutMode = .grid }
        if ProcessInfo.processInfo.arguments.contains("-forceTouch") { layoutMode = .touch }
        if ProcessInfo.processInfo.arguments.contains("-showPanel") { showPanel = true }
        if ProcessInfo.processInfo.arguments.contains("-showSkins") { showSkins = true }
        if ProcessInfo.processInfo.arguments.contains("-showMapping") { showMapping = true }
        if ProcessInfo.processInfo.arguments.contains("-showPaywall") { showPaywall = true }
        if ProcessInfo.processInfo.arguments.contains("-showAddGames") { showAddGames = true }
        if ProcessInfo.processInfo.arguments.contains("-showSettings") { showSettings = true }
    }

    /// Opens the import flow and queues files for it.
    func importGames(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingImports.append(contentsOf: urls)
        showAddGames = true
    }
}
